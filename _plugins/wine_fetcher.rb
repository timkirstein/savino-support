require 'net/http'
require 'uri'
require 'json'
require 'digest'
require 'fileutils'

module Jekyll
  module WinePriceFilter
    def wine_price(price)
      return '' if price.nil?
      format('%.2f', price.to_f).gsub('.', ',') + ' kr'
    end
  end
end

Liquid::Template.register_filter(Jekyll::WinePriceFilter)

module Jekyll
  # The generated wine text is "description. Passer godt til …": the last
  # sentence is the pairing part, which the post already covers. Same rule as
  # the app's recommendation card (_dropLastSentence): cut at the last ". ",
  # keep a single-sentence text as it is.
  module WineDescriptionFilter
    def wine_description(text)
      return '' if text.nil?
      trimmed = text.to_s.rstrip
      last_dot = trimmed.rindex('. ')
      return trimmed if last_dot.nil? || last_dot <= 0
      trimmed[0..last_dot]
    end
  end
end

Liquid::Template.register_filter(Jekyll::WineDescriptionFilter)


module Savino
  ENDPOINT     = 'https://europe-west1-grapemate-f80e3.cloudfunctions.net/blogSearchWines'
  CACHE_DIR    = '.jekyll-cache/wine_fetcher'
  # The endpoint runs a full LLM pipeline (dish analysis + intro text + up to
  # 3 wine descriptions) on a cold cache — this can occasionally take longer
  # than a first-request-only timeout would allow. 45s gives real headroom;
  # MAX_ATTEMPTS retries once more on top of that so a single slow/transient
  # request never permanently leaves a post without wines until it happens to
  # be rebuilt again.
  READ_TIMEOUT_SECONDS = 45
  MAX_ATTEMPTS         = 2
  RETRY_DELAY_SECONDS  = 3

  # Variation across the blog (Dec 2026): most wines that fit a dish share one
  # score, so the same few bottles showed up in every post. The endpoint is
  # asked for a shortlist and the plugin picks the three shown wines. Variety
  # never costs match quality: every pick comes from the candidates whose
  # badge ("Perfekt match", "Meget bra match", …) equals that of the best
  # remaining candidate, and at most DIVERSITY_MAX_SCORE_GAP below it. Among
  # those, a wine already shown in earlier posts, a second wine of the same
  # grape or a third of the same colour is chosen last; a tie keeps the
  # engine's order.
  CANDIDATE_COUNT         = 8
  RESULTS_PER_POST        = 3
  DIVERSITY_PENALTY       = 0.03
  DIVERSITY_MAX_SCORE_GAP = 0.08
  GRAPE_REPEAT_PENALTY    = 0.04
  COLOR_REPEAT_PENALTY    = 0.03
  # Badge bands of _includes/wine-live-card.html (score rounded to percent).
  BADGE_BANDS             = [90, 80, 70].freeze
  @usage = Hash.new(0)

  def self.usage
    @usage
  end

  def self.badge_band(rec)
    pct = (rec['score'].to_f * 100).round
    BADGE_BANDS.find { |b| pct >= b } || 0
  end

  def self.pick_diverse(recommendations, count = RESULTS_PER_POST, home_country = nil)
    return recommendations if recommendations.nil? || recommendations.length <= count

    pool = recommendations.sort_by.with_index { |r, i| [-r['score'].to_f, i] }
    picked = []
    while picked.length < count && !pool.empty?
      top = pool.first
      band = badge_band(top)
      eligible = pool.select do |r|
        badge_band(r) == band && r['score'].to_f >= top['score'].to_f - DIVERSITY_MAX_SCORE_GAP
      end
      choice = eligible.each_with_index.max_by do |r, i|
        [r['score'].to_f -
          DIVERSITY_PENALTY * repeat_use(r, home_country) -
          GRAPE_REPEAT_PENALTY * picked.count { |p| same_grape?(p, r) } -
          COLOR_REPEAT_PENALTY * picked.count { |p| wine_type(p) && wine_type(p) == wine_type(r) },
         -i]
      end.first
      picked << choice
      pool.delete(choice)
    end
    picked.each { |r| @usage[wine_key(r)] += 1 }
    picked.sort_by { |r| -r['score'].to_f }
  end

  # Variety is not worth more than a dish's own country: for a dish with a
  # clear home country (pesto → Italia) wines from that country are never
  # pushed down for having appeared in an earlier post.
  def self.repeat_use(rec, home_country)
    return 0 if home_country && rec.dig('wine', 'country').to_s == home_country.to_s

    @usage[wine_key(rec)]
  end

  # VM answers carry the colour in wine.wineType ("Rødvin", "Hvitvin", …).
  def self.wine_type(rec)
    rec['wineType'] || rec.dig('wine', 'wineType')
  end

  def self.first_grape(rec)
    grapes = rec.dig('wine', 'grapes')
    g = grapes.is_a?(Array) ? grapes.first : rec.dig('wine', 'grape')
    g = g['name'] if g.is_a?(Hash)
    g.to_s.downcase.strip
  end

  def self.same_grape?(a, b)
    ga = first_grape(a)
    !ga.empty? && ga == first_grape(b)
  end

  def self.wine_key(rec)
    (rec.dig('wine', 'code') || rec.dig('wine', 'name') || '').to_s
  end

  def self.post_json(payload)
    uri  = URI(ENDPOINT)
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl      = true
    http.read_timeout = READ_TIMEOUT_SECONDS
    req = Net::HTTP::Post.new(uri.path)
    req['Content-Type'] = 'application/json'
    req['X-Api-Key']    = ENV['SAVINO_API_KEY']
    req.body = JSON.generate(payload)
    req.body.force_encoding('UTF-8')
    http.request(req)
  end

  def self.fetch_wines(dish, api_key)
    cache_key  = Digest::MD5.hexdigest("no|#{dish}|100|500|#{CANDIDATE_COUNT}")
    cache_file = File.join(CACHE_DIR, "#{cache_key}.json")

    if File.exist?(cache_file)
      Jekyll.logger.info 'WineFetcher:', "Cache hit for '#{dish}'"
      return JSON.parse(File.read(cache_file))
    end

    FileUtils.mkdir_p(CACHE_DIR)

    data = nil
    MAX_ATTEMPTS.times do |attempt|
      data = request_wines(dish, api_key)
      break if data

      if attempt < MAX_ATTEMPTS - 1
        Jekyll.logger.warn 'WineFetcher:', "Retrying '#{dish}' (attempt #{attempt + 2}/#{MAX_ATTEMPTS})…"
        sleep RETRY_DELAY_SECONDS
      end
    end
    return nil unless data

    File.write(cache_file, JSON.generate(data))
    data
  end

  # Reports the three wines a post actually shows so the backend's nightly
  # dishDrinkFeedback review judges exactly what visitors see. Best effort:
  # a failure never affects the build.
  def self.report_picks(dish, picks)
    res = post_json(
      action:   'report',
      dishText: dish.encode('UTF-8'),
      marketId: 'no',
      picks:    picks.map do |r|
        {
          name:     r.dig('wine', 'name'),
          code:     r.dig('wine', 'code'),
          wineType: wine_type(r),
          score:    r['score'],
          region:   r.dig('wine', 'region'),
          country:  r.dig('wine', 'country'),
          grape:    first_grape(r)
        }
      end
    )
    Jekyll.logger.warn 'WineFetcher:', "report HTTP #{res.code} for '#{dish}'" unless res.is_a?(Net::HTTPSuccess)
  rescue StandardError => e
    Jekyll.logger.warn 'WineFetcher:', "report failed for '#{dish}': #{e.message}"
  end

  # Intro text written for exactly the wines the post shows (the search
  # response has none: it is asked with skipIntro). nil on failure: no intro
  # is better than one about other wines.
  def self.fetch_intro(dish, picks)
    codes = picks.map { |r| r.dig('wine', 'code') }.compact.map(&:to_s)
    return nil if codes.empty?

    cache_file = File.join(CACHE_DIR, "intro-#{Digest::MD5.hexdigest("no|#{dish}|#{codes.join(',')}")}.json")
    return JSON.parse(File.read(cache_file))['introText'] if File.exist?(cache_file)

    res = post_json(action: 'intro', dishText: dish.encode('UTF-8'), marketId: 'no', codes: codes)
    unless res.is_a?(Net::HTTPSuccess)
      Jekyll.logger.warn 'WineFetcher:', "intro HTTP #{res.code} for '#{dish}'"
      return nil
    end

    intro = JSON.parse(res.body)['introText']
    return nil if intro.nil? || intro.strip.empty?

    FileUtils.mkdir_p(CACHE_DIR)
    File.write(cache_file, JSON.generate('introText' => intro))
    intro
  rescue StandardError => e
    Jekyll.logger.warn 'WineFetcher:', "intro failed for '#{dish}': #{e.message}"
    nil
  end

  def self.request_wines(dish, _api_key)
    res = post_json(
      dishText:   dish.encode('UTF-8'),
      marketId:   'no',
      priceMin:   100,
      priceMax:   500,
      maxResults: CANDIDATE_COUNT,
      # The intro is requested for the three shown wines (fetch_intro).
      skipIntro:  true
    )

    unless res.is_a?(Net::HTTPSuccess)
      Jekyll.logger.warn 'WineFetcher:', "HTTP #{res.code} for '#{dish}'"
      return nil
    end

    data = JSON.parse(res.body)

    unless data['success']
      Jekyll.logger.warn 'WineFetcher:', "API failure for '#{dish}': #{data.inspect}"
      return nil
    end

    data
  rescue StandardError => e
    Jekyll.logger.warn 'WineFetcher:', "#{e.class}: #{e.message}"
    nil
  end
end

Jekyll::Hooks.register :posts, :pre_render do |post|
  dish = post.data['dish']
  next unless dish

  api_key = ENV['SAVINO_API_KEY']
  unless api_key
    Jekyll.logger.warn 'WineFetcher:', "SAVINO_API_KEY not set — skipping '#{dish}'"
    next
  end

  Jekyll.logger.info 'WineFetcher:', "Fetching wines for '#{dish}'…"
  data = Savino.fetch_wines(dish, api_key)
  next unless data

  candidates = data['recommendations'] || []
  picks = Savino.pick_diverse(candidates, Savino::RESULTS_PER_POST, data.dig('meta', 'homeCountry'))
  post.data['wine_recommendations'] = picks
  # A backend without skipIntro still sends an intro for its own top three;
  # it is only right when the picks are those three.
  own_intro = data['introText'].to_s.strip
  fallback = own_intro.empty? || picks != candidates.first(picks.length) ? nil : own_intro
  post.data['wine_intro'] = Savino.fetch_intro(dish, picks) || fallback
  Savino.report_picks(dish, picks)
  Jekyll.logger.info 'WineFetcher:', "#{picks&.length || 0} wines ready"
end

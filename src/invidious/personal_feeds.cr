# Popular and Trending for the account asking (ArikTube extension).
#
# A viewer who is logged in gets the suggestion bot's lane for that account;
# everybody else, and any account without the lane, gets the instance's feed.
module Invidious::PersonalFeeds
  extend self

  POPULAR_COOKIE  = "POPULAR_VIEWER"
  TRENDING_COOKIE = "TRENDING_VIEWER"

  # One path each, so no client ever sends these to /api/v1/auth/*, where a
  # stored cookie would override the SID an app sets by hand.
  COOKIE_PATHS = {
    POPULAR_COOKIE  => "/api/v1/popular",
    TRENDING_COOKIE => "/api/v1/trending",
  }
  COOKIE_LIFETIME = 30.days

  # The token scope a personal feed needs: it reveals no more than this does.
  FEED_REQUEST = HTTP::Request.new("GET", "/api/v1/auth/feed")

  # The viewer's own Popular, or nil when the instance's feed should be served.
  def popular(env) : Array(SearchVideo)?
    personal_feed(env, CONFIG.personal_popular_lane, POPULAR_COOKIE).try &.first
  end

  # The viewer's own Trending and its playlist id, or nil like `popular`.
  def trending(env) : {Array(SearchVideo), String}?
    personal_feed(env, CONFIG.personal_trending_lane, TRENDING_COOKIE)
  end

  # Lets an app that logs in only on /api/v1/auth/* be recognised on the feeds.
  def remember_viewer(env, sid : String) : Nil
    return if CONFIG.personal_popular_lane.empty? && CONFIG.personal_trending_lane.empty?

    COOKIE_PATHS.each do |name, path|
      env.response.cookies << HTTP::Cookie.new(
        name: name,
        value: sid,
        path: path,
        expires: Time.utc + COOKIE_LIFETIME,
        secure: CONFIG.https_only,
        http_only: true,
        samesite: HTTP::Cookie::SameSite::Lax
      )
    end
  end

  # The playlist behind one account's lane, or nil when it has none.
  def lane_playlist(email : String, lane : String) : String?
    PG_DB.query_one?(
      "SELECT plid FROM suggest.lanes WHERE account = $1 AND lane = $2",
      email, lane, as: String?)
  end

  private def personal_feed(env, lane : String, cookie : String) : {Array(SearchVideo), String}?
    return if lane.empty?
    return unless email = viewer_email(env, cookie)
    return unless plid = lane_playlist(email, lane)

    videos = Invidious::PlaylistFeeds.feed_videos([plid])
    videos.empty? ? nil : {videos, plid}
  rescue ex
    LOGGER.warn("PersonalFeeds: serving the instance's feed instead (#{ex.message})")
    nil
  end

  private def viewer_email(env, cookie : String) : String?
    if user = env.get?("user")
      return user.as(User).email
    end

    if sid = env.request.cookies[cookie]?.try(&.value)
      return if sid.starts_with?("v1:")
      return Invidious::Database::SessionIDs.select_email(sid)
    end

    token_email(env.request.headers["Authorization"]?)
  end

  private def token_email(authorization : String?) : String?
    return unless authorization && authorization.starts_with?("Bearer ")

    token = JSON.parse(URI.decode_www_form(authorization.lchop("Bearer ")))
    session = URI.decode_www_form(token["session"].as_s)
    Invidious::Helpers::Tokens.validate_request(token, session, FEED_REQUEST, HMAC_KEY)
    Invidious::Database::SessionIDs.select_email(session)
  rescue ex
    LOGGER.debug("PersonalFeeds: ignoring a token (#{ex.message})")
    nil
  end
end

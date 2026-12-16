# Streams one googlevideo file to the player in pieces, resuming at the exact byte where a piece broke off.
# Raises `BrokenUpstream` when googlevideo stays unusable, so the player gets a dropped connection, never a hang.
class Invidious::Routes::MediaRelay
  PIECE_BYTES                   = 10_485_760_i64
  MAX_FAILURES_WITHOUT_PROGRESS =              5
  PAUSE_PER_FAILURE             = 200.milliseconds
  COPY_BUFFER_BYTES             = 32_768

  # Anchored, so a look-alike such as `evil.googlevideo.com.attacker.net` never matches.
  GOOGLEVIDEO_HOST = /\A[\w-]+\.(?:googlevideo|c\.youtube)\.com\z/

  class BrokenUpstream < IO::Error
  end

  class MovedElsewhere < BrokenUpstream
    getter location : URI

    def initialize(@location)
      super("googlevideo moved the file to #{@location.host}")
    end
  end

  @next_byte : Int64
  @last_byte : Int64?

  def initialize(
    @env : HTTP::Server::Context,
    @client : HTTP::Client,
    @upstream : URI,
    @url : String,
    @headers : HTTP::Headers,
    requested_range : {Int64, Int64?},
    @region : String?,
    &@connect : URI -> HTTP::Client
  )
    @first_byte, @last_byte = requested_range
    @next_byte = @first_byte
    @answer_started = false
    @finished = false
    @failures_without_progress = 0
    @headers["Accept-Encoding"] = "identity"
  end

  def relay : Nil
    until @finished
      byte_before_piece = @next_byte
      begin
        relay_next_piece
      rescue HTTP::Server::ClientError
        return
      rescue ex
        @failures_without_progress = 0 if @next_byte > byte_before_piece
        recover_from(ex)
      else
        @failures_without_progress = 0
      end
    end
  ensure
    @client.close
  end

  private def relay_next_piece : Nil
    piece_end = end_of_piece
    @headers["Range"] = "bytes=#{@next_byte}-#{piece_end}"

    failure : Exception? = nil
    begin
      @client.get(@url, @headers) do |reply|
        pass_on(reply, piece_end)
      rescue ex
        failure = ex
        prevent_client_from_repeating_the_request
      end
    rescue ex
      failure ||= ex
    end
    raise failure if failure
  end

  # `HTTP::Client` re-sends the same range and re-runs its block after a failure, unless it was closed.
  private def prevent_client_from_repeating_the_request : Nil
    @client.close
  end

  private def pass_on(reply, piece_end : Int64) : Nil
    if @answer_started
      reject_unless_next_piece(reply)
    elsif location = reply.headers["Location"]?
      @finished = true
      return redirect_player_to(location)
    else
      start_answer(reply)
    end

    copy_body(reply)
    check_everything_arrived_up_to(piece_end)
  end

  private def reject_unless_next_piece(reply) : Nil
    return if reply.status_code == 206

    location = reply.headers["Location"]?.try { |url| URI.parse(url) }
    raise MovedElsewhere.new(location) if location && location.host.try(&.matches?(GOOGLEVIDEO_HOST))
    raise BrokenUpstream.new("googlevideo answered #{reply.status_code}")
  end

  private def end_of_piece : Int64
    end_of_full_piece = @next_byte + PIECE_BYTES - 1
    {end_of_full_piece, @last_byte || end_of_full_piece}.min
  end

  private def start_answer(reply) : Nil
    response = @env.response
    player_asked_for_range = @env.request.headers.has_key?("Range")
    response.status_code = !player_asked_for_range && reply.status_code == 206 ? 200 : reply.status_code

    reply.headers.each do |key, value|
      next if RESPONSE_HEADERS_BLACKLIST.includes?(key.downcase) || key.downcase == "content-range"
      response.headers[key] = value
    end
    response.headers["Access-Control-Allow-Origin"] = "*"
    name_download

    if reply.status_code == 206 && (file_bytes = reply.headers["Content-Range"]?.try(&.split('/').last.to_i64?))
      last_byte = {@last_byte || file_bytes - 1, file_bytes - 1}.min
      @last_byte = last_byte
      response.headers["Content-Range"] = "bytes #{@first_byte}-#{last_byte}/#{file_bytes}" if player_asked_for_range
      response.content_length = last_byte - @first_byte + 1
    else
      @last_byte = nil
    end

    @answer_started = true
  end

  private def name_download : Nil
    return unless title = @env.params.query["title"]?
    filename = URI.encode_www_form(title, space_to_plus: false)
    @env.response.headers["Content-Disposition"] = "attachment; filename=\"#{filename}\"; filename*=UTF-8''#{filename}"
  end

  private def redirect_player_to(location) : Nil
    url = Invidious::HttpServer::Utils.proxy_video_url(location, region: @region)
    if title = @env.params.query["title"]?
      url = "#{url}&title=#{URI.encode_www_form(title)}"
    end
    @env.response.headers["Access-Control-Allow-Origin"] = "*"
    @env.redirect url
  end

  private def copy_body(reply) : Nil
    buffer = Bytes.new(COPY_BUFFER_BYTES)
    while (bytes_read = reply.body_io.read(buffer)) > 0
      @env.response.write(buffer[0, bytes_read])
      @next_byte += bytes_read
    end
  end

  private def check_everything_arrived_up_to(piece_end : Int64) : Nil
    last_byte = @last_byte
    if last_byte.nil? || @next_byte > last_byte
      @finished = true
    elsif @next_byte <= piece_end
      raise BrokenUpstream.new("googlevideo closed the connection mid-piece")
    end
  end

  private def move_to(location : URI) : Nil
    @upstream = URI.new(scheme: "https", host: location.host)
    @url = location.request_target
  end

  private def recover_from(failure : Exception) : Nil
    @failures_without_progress += 1
    description = "videoplayback broke at byte #{@next_byte} of #{@last_byte || "unknown"} (#{failure.class}: #{failure.message})"

    if @failures_without_progress >= MAX_FAILURES_WITHOUT_PROGRESS
      LOGGER.error("#{description}, giving up")
      @env.response.headers.clear
      raise BrokenUpstream.new(description)
    end

    LOGGER.warn("#{description}, resuming on a new connection")
    sleep PAUSE_PER_FAILURE * (@failures_without_progress - 1)
    @client.close
    move_to(failure.location) if failure.is_a?(MovedElsewhere)
    @client = @connect.call(@upstream)
  end
end

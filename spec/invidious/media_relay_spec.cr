require "../spec_helper"
require "../parsers_helper"
require "socket"
require "../../src/invidious/http_server/utils"
require "../../src/invidious/routes/routes"
require "../../src/invidious/routes/media_relay"

HOST_URL = "http://invidious.test"

# A googlevideo that serves ranges of one file and misbehaves on the requests it is told to.
class MockGooglevideo
  enum Fault
    HangUpBeforeReply
    BreakOffMidBody
    Refuse
    MoveElsewhere
    MoveOffGooglevideo
  end

  FILE_BYTES             = Invidious::Routes::MediaRelay::PIECE_BYTES * 2 + 12_345
  BYTES_BEFORE_BREAK_OFF = 1_000_000
  FILE                   = Bytes.new(FILE_BYTES.to_i) { |index| (index % 251).to_u8 }

  MOVED_TO = "https://rr9---sn-moved.googlevideo.com/videoplayback?moved=1"
  OFF_SITE = "https://evil.googlevideo.com.attacker.test/videoplayback"

  getter paths_requested = [] of String
  getter ranges_requested = [] of String
  getter connections_accepted = 0

  def initialize(@faults = {} of Int32 => Fault, @every_request_after : Int32? = nil)
    @server = TCPServer.new("127.0.0.1", 0)
    spawn run
  end

  def connect : HTTP::Client
    HTTP::Client.new("127.0.0.1", @server.local_address.port)
  end

  def close
    @server.close
  end

  private def run
    while socket = @server.accept?
      @connections_accepted += 1
      spawn serve(socket)
    end
  end

  private def serve(socket)
    while request = HTTP::Request.from_io(socket).as?(HTTP::Request)
      paths_requested << request.resource
      ranges_requested << request.headers["Range"]
      break unless answer(socket, request.headers["Range"], fault_for(ranges_requested.size))
    end
  rescue IO::Error
  ensure
    socket.close
  end

  private def fault_for(request_number) : Fault?
    from_then_on = @every_request_after
    return Fault::Refuse if from_then_on && request_number > from_then_on
    @faults[request_number]?
  end

  private def answer(socket, range, fault) : Bool
    return false if fault.try(&.hang_up_before_reply?)

    if fault.try(&.refuse?)
      socket << "HTTP/1.1 403 Forbidden\r\nContent-Length: 6\r\n\r\ndenied"
      socket.flush
      return true
    end

    if fault.try(&.move_elsewhere?) || fault.try(&.move_off_googlevideo?)
      location = fault.try(&.move_elsewhere?) ? MOVED_TO : OFF_SITE
      socket << "HTTP/1.1 302 Found\r\nLocation: #{location}\r\nContent-Length: 0\r\n\r\n"
      socket.flush
      return true
    end

    first, last = range.lchop("bytes=").split('-').map(&.to_i64)
    last = {last, FILE_BYTES - 1}.min
    body = FILE[first..last]
    socket << "HTTP/1.1 206 Partial Content\r\nContent-Type: video/webm\r\n"
    socket << "Content-Range: bytes #{first}-#{last}/#{FILE_BYTES}\r\nContent-Length: #{body.size}\r\n\r\n"
    breaks_off = fault.try(&.break_off_mid_body?) || false
    socket.write(breaks_off ? body[0, BYTES_BEFORE_BREAK_OFF] : body)
    socket.flush
    !breaks_off
  end
end

Spectator.describe Invidious::Routes::MediaRelay do
  let(hosts_connected_to) { [] of String? }

  def play(googlevideo : MockGooglevideo, range : String? = "bytes=0-") : HTTP::Client::Response
    player_sees = IO::Memory.new
    request = HTTP::Request.new("GET", "/videoplayback")
    request.headers["Range"] = range if range
    context = HTTP::Server::Context.new(request, HTTP::Server::Response.new(player_sees))

    relay = Invidious::Routes::MediaRelay.new(
      context, googlevideo.connect, URI.parse("https://rr1---sn-first.googlevideo.com"), "/videoplayback", HTTP::Headers.new, parse_range(range), nil
    ) do |upstream|
      hosts_connected_to << upstream.host
      googlevideo.connect
    end
    relay.relay
    context.response.close

    HTTP::Client::Response.from_io(player_sees.rewind)
  ensure
    googlevideo.close
  end

  def same_bytes?(reply, expected : Bytes) : Bool
    reply.body.to_slice == expected
  end

  it "delivers every piece of a healthy file" do
    googlevideo = MockGooglevideo.new
    reply = play(googlevideo)

    expect(reply.status_code).to eq(206)
    expect(reply.headers["Content-Range"]).to eq("bytes 0-#{MockGooglevideo::FILE_BYTES - 1}/#{MockGooglevideo::FILE_BYTES}")
    expect(same_bytes?(reply, MockGooglevideo::FILE)).to be_true
    expect(googlevideo.connections_accepted).to eq(1)
  end

  it "delivers the whole file when googlevideo hangs up between pieces" do
    googlevideo = MockGooglevideo.new({
      2 => MockGooglevideo::Fault::HangUpBeforeReply,
      3 => MockGooglevideo::Fault::HangUpBeforeReply,
      5 => MockGooglevideo::Fault::HangUpBeforeReply,
      6 => MockGooglevideo::Fault::HangUpBeforeReply,
    })

    expect(same_bytes?(play(googlevideo), MockGooglevideo::FILE)).to be_true
  end

  it "resumes at the exact byte when a piece breaks off" do
    googlevideo = MockGooglevideo.new({2 => MockGooglevideo::Fault::BreakOffMidBody})
    reply = play(googlevideo)
    break_off_byte = Invidious::Routes::MediaRelay::PIECE_BYTES + MockGooglevideo::BYTES_BEFORE_BREAK_OFF

    expect(same_bytes?(reply, MockGooglevideo::FILE)).to be_true
    expect(googlevideo.ranges_requested[2]).to start_with("bytes=#{break_off_byte}-")
  end

  it "never writes a refusal into the middle of the video" do
    googlevideo = MockGooglevideo.new({2 => MockGooglevideo::Fault::Refuse})

    expect(same_bytes?(play(googlevideo), MockGooglevideo::FILE)).to be_true
  end

  it "follows googlevideo to another server and resumes at the same byte" do
    googlevideo = MockGooglevideo.new({2 => MockGooglevideo::Fault::MoveElsewhere})
    reply = play(googlevideo)

    expect(same_bytes?(reply, MockGooglevideo::FILE)).to be_true
    expect(hosts_connected_to).to eq(["rr9---sn-moved.googlevideo.com"])
    expect(googlevideo.paths_requested[2]).to eq("/videoplayback?moved=1")
    expect(googlevideo.ranges_requested[2]).to eq(googlevideo.ranges_requested[1])
  end

  it "never follows a move to a host outside googlevideo" do
    googlevideo = MockGooglevideo.new({2 => MockGooglevideo::Fault::MoveOffGooglevideo})

    expect(same_bytes?(play(googlevideo), MockGooglevideo::FILE)).to be_true
    expect(hosts_connected_to).to eq(["rr1---sn-first.googlevideo.com"])
  end

  it "raises instead of leaving the player waiting when googlevideo keeps refusing" do
    googlevideo = MockGooglevideo.new(every_request_after: 1)

    expect { play(googlevideo) }.to raise_error(Invidious::Routes::MediaRelay::BrokenUpstream)
  end

  it "serves exactly the range the player asked for" do
    reply = play(MockGooglevideo.new, "bytes=100-299")

    expect(reply.headers["Content-Length"]).to eq("200")
    expect(same_bytes?(reply, MockGooglevideo::FILE[100..299])).to be_true
  end

  it "answers 200 with the whole file when the player sends no range" do
    reply = play(MockGooglevideo.new, nil)

    expect(reply.status_code).to eq(200)
    expect(same_bytes?(reply, MockGooglevideo::FILE)).to be_true
  end
end

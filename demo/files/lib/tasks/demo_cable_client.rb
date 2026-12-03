require "io/wait"
require "json"
require "securerandom"
require "socket"

# A WebSocket client of the demo app's Action Cable, just enough of RFC 6455 for the demo: it opens the
# connection, as the user that it claims to be, sends text frames, masked as a client must, and reads the
# server's frames, answering its pings. Action Cable's own messages are JSON, in text frames.
class DemoCableClient
  # What Action Cable answers a subscription with.
  ANSWERS = %w[confirm_subscription reject_subscription].freeze

  def initialize(uri, user:)
    @uri  = uri
    @user = user
  end

  # Opens the connection and waits for Action Cable's welcome. Returns whether it was welcomed.
  def open
    host    = "#{@uri.host}:#{@uri.port}"
    @socket = TCPSocket.new(@uri.host, @uri.port, connect_timeout: 5)
    @socket.write(
      "GET /cable HTTP/1.1\r\nHost: #{host}\r\nOrigin: http://#{host}\r\nUpgrade: websocket\r\n" \
      "Connection: Upgrade\r\nSec-WebSocket-Key: #{SecureRandom.base64(16)}\r\nSec-WebSocket-Version: 13\r\n" \
      "Sec-WebSocket-Protocol: actioncable-v1-json\r\nX-Demo-User: #{@user}\r\n\r\n"
    )
    status = @socket.gets.to_s
    nil while (line = @socket.gets) && line != "\r\n"
    status.include?(" 101 ") && receive(5).any? { |message| message["type"] == "welcome" }
  end

  # Subscribes to a room of the chat. Returns [String] the channel's answer, "confirm_subscription" or
  # "reject_subscription", or nil when none came within 5 seconds.
  def subscribe(room)
    @identifier = JSON.generate(channel: "ChatChannel", room: room)
    command(command: "subscribe", identifier: @identifier)
    deadline = Time.now + 5
    while Time.now < deadline && !closed?
      answer = receive(1).map { |message| message["type"] }.find { |type| ANSWERS.include?(type) }
      return answer if answer
    end
    nil
  end

  # Asks the channel to perform its speak action, which broadcasts the text to the room.
  def speak(text)
    command(command: "message", identifier: @identifier, data: JSON.generate(action: "speak", text: text))
  end

  # Returns [Array<Hash>] the messages that the server sent within `seconds`, answering its pings.
  def receive(seconds)
    messages = []
    deadline = Time.now + seconds
    while !@closed && (left = deadline - Time.now).positive? && @socket.wait_readable(left)
      opcode, data = read_frame
      case opcode
      when 1 then messages << JSON.parse(data)
      when 8, nil then @closed = true
      when 9 then write_frame(10, data)
      end
    end
    messages
  end

  def closed? = @closed || @socket.nil?

  def close
    write_frame(8, "") if @socket && !@closed
  rescue SystemCallError, IOError
    nil
  ensure
    @socket&.close
    @closed = true
  end

  private

  def command(hash) = write_frame(1, JSON.generate(hash))

  # The server's frames are not masked. Action Cable's messages are small, so never fragmented.
  def read_frame
    header = @socket.read(2)
    return unless header && header.bytesize == 2

    first, second = header.unpack("CC")
    length        = second & 0x7f
    length        = @socket.read(2).unpack1("n") if length == 126
    length        = @socket.read(8).unpack1("Q>") if length == 127
    [first & 0x0f, @socket.read(length).to_s]
  end

  def write_frame(opcode, data)
    payload = data.b
    length  = payload.bytesize
    header  = [0x80 | opcode].pack("C")
    header << (length < 126 ? [0x80 | length].pack("C") : [0x80 | 126, length].pack("Cn"))
    mask    = SecureRandom.random_bytes(4)
    masked  = payload.bytes.each_with_index.map { |byte, i| byte ^ mask.getbyte(i % 4) }.pack("C*")
    @socket.write(header + mask + masked)
  end
end

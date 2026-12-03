# Events built as the MongoDB Ruby driver builds them (Mongo::Monitoring::Publishable and
# Mongo::Server::ConnectionBase#deliver), since no MongoDB server is available to the tests.
module MongoCommandEvents
  def address
    Mongo::Address.new("db.example.com:27017")
  end

  # The payload of a command message, as Mongo::Protocol::Msg#payload gives it.
  def command_payload(command, database: "blog", request_id: 7)
    BSON::Document.new(
      command_name:  command.keys.first.to_s,
      database_name: database,
      command:       command,
      request_id:    request_id,
      reply:         command
    )
  end

  def started_event(payload, operation_id: 11)
    Mongo::Monitoring::Event::CommandStarted.generate(
      address, operation_id, payload,
      socket_object_id: 1, connection_id: 3, connection_generation: 1, server_connection_id: 42
    )
  end

  def succeeded_event(command, duration: 0.0125, **)
    payload = command_payload(command, **)
    started = started_event(payload)
    reply   = {reply: BSON::Document.new("ok" => 1, "cursor" => {"id" => 0, "firstBatch" => []})}
    Mongo::Monitoring::Event::CommandSucceeded.generate(
      address, 11, payload, reply, duration, started_event: started, server_connection_id: 42
    )
  end

  def failed_event(command, message:, failure: nil, duration: 0.5, **)
    payload = command_payload(command, **)
    started = started_event(payload)
    Mongo::Monitoring::Event::CommandFailed.generate(
      address, 11, payload, message, failure, duration, started_event: started, server_connection_id: 42
    )
  end

  # The command that the driver sends, with the keys that it adds to every command.
  def find_command
    {
      "find"         => "articles",
      "filter"       => {"title" => "Hello"},
      "limit"        => 1,
      "lsid"         => {"id" => BSON::Binary.new("0123456789abcdef", :uuid)},
      "$clusterTime" => {"clusterTime" => BSON::Timestamp.new(1, 1), "signature" => {"keyId" => 0}}
    }
  end
end

class ChatChannel < ApplicationCable::Channel
  def subscribed
    reject if params[:room] == "closed"
  end

  def speak(data)
    transmit({text: data["text"], password: data["password"]})
  end

  def shout(_data)
    raise ArgumentError, "Too loud"
  end
end

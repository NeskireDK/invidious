require "../spec_helper"
require "../../src/invidious/personal_feeds"

private module Reply
  extend self

  def cookies(popular_lane : String, trending_lane : String) : HTTP::Cookies
    CONFIG.personal_popular_lane = popular_lane
    CONFIG.personal_trending_lane = trending_lane
    context = HTTP::Server::Context.new(
      HTTP::Request.new("GET", "/api/v1/auth/history"),
      HTTP::Server::Response.new(IO::Memory.new))
    Invidious::PersonalFeeds.remember_viewer(context, "session")
    context.response.cookies
  ensure
    CONFIG.personal_popular_lane = ""
    CONFIG.personal_trending_lane = ""
  end
end

Spectator.describe Invidious::PersonalFeeds do
  describe "#remember_viewer" do
    it "hands out one cookie per feed, readable by that feed alone" do
      paths = Reply.cookies("home-mix", "just-uploaded").map(&.path)
      expect(paths).to contain_exactly("/api/v1/popular", "/api/v1/trending")
    end

    it "never uses the SID name, which would replace an app's own login" do
      expect(Reply.cookies("home-mix", "just-uploaded")["SID"]?).to be_nil
    end

    it "hides the session from scripts" do
      expect(Reply.cookies("home-mix", "just-uploaded").all?(&.http_only)).to be_true
    end

    it "sets nothing while personal feeds are off" do
      expect(Reply.cookies("", "").size).to eq(0)
    end
  end
end

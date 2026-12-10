# frozen_string_literal: true

require 'cinch'
require_relative '../classes/Util'
require_relative '../classes/PluginBase'
require 'net/http'
require 'json'
require 'uri'

# NowPlaying — :np / :np.link
#
# Reports what oz is now playing in la.playa (tunes.casuconsulto.click).
# Source: GET /api/player/now (public json, oz's passcode-authenticated
# session only; visitors never overwrite it).
#
#   :np       -> ♪ NP: <title> - <artist>
#   :np.link  -> ♪ NP: <title> - <artist> | <listen link>
#
# Anyone in the channel may run it. If nothing is playing — or the
# endpoint can't be reached — it sends nothing at all, no message, no
# error (failures are logged to stdout only).
class NowPlaying < PluginBase
  NOW_PLAYING_URL = 'https://tunes.casuconsulto.click/api/player/now'

  cmd "np", desc: ":np - show what oz is now playing in la.playa"
  subcmd "np", "link", desc: ":np.link - now playing, with the listen link", method: :np_link

  def np(m)
    reply_now_playing(m, false)
  end

  def np_link(m)
    reply_now_playing(m, true)
  end

  def reply_now_playing(m, with_link)
    data = fetch_now_playing
    text = self.class.format_np(data, with_link)
    m.reply(text) if text
  rescue => e
    puts "[NowPlaying] error: #{e.class}: #{e.message}"
    nil
  end

  def fetch_now_playing
    uri = URI(NOW_PLAYING_URL)
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = (uri.scheme == 'https')
    http.open_timeout = 5
    http.read_timeout = 10
    res = http.get(uri.request_uri, 'User-Agent' => '[0] tcpbot / now-playing')
    return nil unless res.is_a?(Net::HTTPSuccess)
    JSON.parse(res.body)
  rescue => e
    puts "[NowPlaying] fetch failed: #{e.class}: #{e.message}"
    nil
  end

  TUNES_BASE = 'https://tunes.casuconsulto.click'

  # Formats parsed /api/player/now json into the reply line, or nil when
  # nothing should be sent (not playing, stale, or no track).
  # Real shape (verified live dec 9): the track nests under "track",
  # is_playing/stale live at the top level, and listen_url is a relative
  # path ("/listen/<id>/").
  def self.format_np(data, with_link)
    return nil unless data.is_a?(Hash)
    return nil unless data['is_playing']
    return nil if data['stale']
    track = data['track']
    return nil unless track.is_a?(Hash)
    title = track['title'].to_s.strip
    artist = track['artist'].to_s.strip
    return nil if title.empty?
    line = "♪ NP: #{title}"
    line += " - #{artist}" unless artist.empty?
    if with_link
      # short_url ("/listen/<uuid>/") wins when present; listen_url is
      # the fallback — old or null-cover states can come back without
      # a short url. both are relative paths.
      link = (track['short_url'] || track['listen_url']).to_s.strip
      unless link.empty?
        link = TUNES_BASE + link if link.start_with?('/')
        line += " | #{link}"
      end
    end
    line
  end
end

# frozen_string_literal: true

require 'cinch'
require_relative '../classes/Util.rb'

# In-channel paste creation: :paste <plugname> uploads plugin
# source through the paste provider layer (classes/
# PasteProviders.rb — casu/dpaste/ix dispatch, config order),
# language ruby. Retired the old shell-out to a `pastebin`
# cli; no paste gems, no external binary.
class Pastebin
  include Cinch::Plugin
  include Hooks::ACLHook
  include Util::PluginHelper
  include Util::PasteMaker
  set :prefix, /^:/
  @clist = %w[paste]
  @@commands["paste"] = ":paste <plugname> - output plugin source to pastebin"
  @@levelRequired = 10
  match /paste ([a-zA-Z][a-zA-Z0-9]+)/, method: :pastebin

  # Uploads plugin source file via the provider layer.
  #
  # @param m [Cinch::Message] The incoming IRC message
  # @param modname [String] Target plugin name
  # @return [void]
  def pastebin(m, modname)
    unless aclcheck(m)
      m.reply("#{m.user.nick}: your access level is not high enough for this command.")
      return
    end
    path = "./plugins/#{modname}.rb"
    unless File.exist?(path)
      m.reply("#{modname} not found...")
      return
    end
    code = File.read(path)
    link = paste(code, "#{modname} src", 'ruby')
    m.reply(link ? "#{m.user.nick}: #{link}"
                 : "#{m.user.nick}: paste upload failed")
  end
end

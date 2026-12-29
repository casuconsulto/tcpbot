# frozen_string_literal: true

require 'cinch'
require 'open-uri'
require_relative '../classes/Util.rb'

# Inspects plugin source code live in chat and uploads to pastebin.
#
# @author [0] Core Team
class CodeView
  include Cinch::Plugin
  include Hooks::ACLHook
  include Util::PluginHelper
  include Util::PasteMaker
  set :prefix, /^:/
  @clist = %w{paste}
  @@commands["paste"] = ":paste <plugname> - output plugin source to pastebin"
  @@levelRequired = 10
  match /paste ([a-zA-Z][a-zA-Z0-9]+)/, method: :pastebin;

  # Reads source file for specified plugin and uploads to pastebin.
  #
  # @param m [Cinch::Message] The incoming IRC message
  # @param modname [String] Target plugin name
  # @return [void]
  def pastebin(m, modname) 
    response = "#{m.user.nick}: "
    if(!aclcheck(m)) 
      response << "your access level is not high enough for this command."
    end
    path = "./plugins/#{modname}.rb"
    if(File.exist?(path))
      code = File.read(path)
      link = paste(code, "#{modname} src", 'ruby')
      response << (link || "paste upload failed")
    else
      response << "#{modname} not found..."
    end
    m.reply response
  end
end




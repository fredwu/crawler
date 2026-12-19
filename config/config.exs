import Config

config :logger,
  compile_time_purge_matching: [[level_lower_than: :info]]

if File.exists?("config/#{config_env()}.exs") do
  import_config("#{config_env()}.exs")
end

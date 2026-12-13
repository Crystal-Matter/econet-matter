require "./fake_heater"

storage_path = ARGV[0]? || abort("Pass a path for the temporary Matter state file")
Log.setup(:warn)
power = -> : Float64? { 450.5 }
account = FakeAccount.new([FakeHeater.new("fixture-heater", "Hot water"), FakeHeater.new("fixture-heater-2", "Granny flat")])
bridge = EcoNetMatter::Bridge.new(account, Matter::Storage::YamlFile.new(storage_path), port: 0,
  power_watts: power, power_serial: "fixture-heater")
Process.on_terminate { bridge.shutdown! }
bridge.start
abort("Matter fixture failed to start") unless bridge.running?
puts "Matter fixture port: #{bridge.port}"
STDOUT.flush
bridge.await_shutdown

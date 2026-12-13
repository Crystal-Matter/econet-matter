require "spec"
require "./support/fake_heater"
require "../src/econet_matter/cli"

describe EcoNetMatter::CLI do
  it "keeps bridge trace logs and MQTT reconnects while filtering MQTT packet dumps" do
    builder = Log::Builder.new
    backend = Log::MemoryBackend.new
    EcoNetMatter::CLI.configure_logging(:trace, backend, builder: builder)

    builder.for("econet_matter").trace { "bridge trace" }
    builder.for("matter.transport").debug { "Matter debug" }
    builder.for("mqtt").debug { "MQTT packet dump" }
    builder.for("mqtt.tcp").trace { "MQTT packet trace" }
    builder.for("mqtt").info { "reconnected after 1 attempt(s)" }

    backend.entries.map(&.message).should eq(["bridge trace", "Matter debug", "reconnected after 1 attempt(s)"])
  end

  it "keeps the Matter library's request logs out at info" do
    builder = Log::Builder.new
    backend = Log::MemoryBackend.new
    EcoNetMatter::CLI.configure_logging(:info, backend, builder: builder)

    builder.for("econet_matter").info { "bridge info" }
    builder.for("matter.protocol.interaction_router").info { "ReadRequest" }
    builder.for("matter.device").warn { "Matter warning" }

    backend.entries.map(&.message).should eq(["bridge info", "Matter warning"])
  end

  it "honors stricter log levels for both the bridge and MQTT" do
    builder = Log::Builder.new
    backend = Log::MemoryBackend.new
    EcoNetMatter::CLI.configure_logging(:warn, backend, builder: builder)

    builder.for("econet_matter").info { "bridge info" }
    builder.for("mqtt").info { "MQTT info" }
    builder.for("mqtt").warn { "MQTT warning" }

    backend.entries.map(&.message).should eq(["MQTT warning"])
  end
end

describe "EcoNetMatter::CLI.select_heaters" do
  it "bridges every heater, or the ones named by serial number" do
    account = FakeAccount.new([FakeHeater.new("serial-a"), FakeHeater.new("serial-b")])
    EcoNetMatter::CLI.select_heaters(account, nil).map(&.serial_number).should eq(["serial-a", "serial-b"])
    serials = EcoNetMatter::CLI.serial_numbers(" serial-b, ,serial-b ")
    serials.should eq(["serial-b"])
    EcoNetMatter::CLI.select_heaters(account, serials).map(&.serial_number).should eq(["serial-b"])
    expect_raises(ArgumentError, /serial-z/) { EcoNetMatter::CLI.select_heaters(account, ["serial-z"]) }
    expect_raises(ArgumentError, /no water heaters/) { EcoNetMatter::CLI.select_heaters(FakeAccount.new([] of FakeHeater), nil) }
  end
end

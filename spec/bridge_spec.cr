require "spec"
require "./support/fake_heater"

private alias Bridge = EcoNetMatter::Bridge
private alias Unit = EcoNetMatter::Unit
private alias Mode = EcoNetMatter::Mode
private alias Thermostat = EcoNetMatter::Thermostat
private alias SystemMode = Matter::Cluster::Thermostat::SystemMode
private alias StatusCode = Matter::InteractionModel::StatusCode

private def bridge(heaters = [FakeHeater.new], storage = Matter::Storage::Memory.new) : Bridge
  Bridge.new(FakeAccount.new(heaters), storage, port: 0)
end

# A controller's write: Matter handlers run with the protocol lock held
private def write(bridge : Bridge, cluster : Matter::Cluster::Base, attribute : UInt32, value : TLV::Any)
  bridge.with_protocol_lock { cluster.write_attribute(attribute, value) }
end

private def parts(bridge : Bridge, endpoint : UInt16) : Array(UInt16)
  descriptor = bridge.node.endpoint!(endpoint).get_cluster!(Matter::Cluster::Descriptor)
  descriptor.read_attribute(Matter::Cluster::Descriptor::ATTR_PARTS_LIST, nil).as(TLV::Any).value.as(Array).map(&.as(TLV::Any).value.as(Int).to_u16).sort!
end

describe EcoNetMatter::Bridge do
  it "bridges each heater as a thermostat with water heater and electrical sensor parts" do
    device = bridge
    node = device.node
    node.validate.should be_empty
    unit = device.units.first
    unit.endpoints.should eq(Unit::Endpoints.new(2_u16, 3_u16, 4_u16))

    node.endpoint!(1_u16).device_types.map(&.device_type_id.id).should eq([Matter::DeviceType::AGGREGATOR])
    node.endpoint!(2_u16).device_types.map(&.device_type_id.id).should eq([Matter::DeviceType::THERMOSTAT, Matter::DeviceType::BRIDGED_NODE])
    node.endpoint!(3_u16).device_types.map(&.device_type_id.id).should eq([Bridge::WATER_HEATER_TYPE])
    node.endpoint!(4_u16).device_types.map(&.device_type_id.id).should eq([Bridge::ELECTRICAL_TYPE])
    parts(device, 1_u16).should eq([2_u16, 3_u16, 4_u16])
    parts(device, 2_u16).should eq([3_u16, 4_u16])

    node.endpoint!(3_u16).has_cluster?(Unit::Management::CLUSTER_ID).should be_true
    node.endpoint!(3_u16).has_cluster?(Unit::WaterMode::CLUSTER_ID).should be_true
    node.endpoint!(4_u16).has_cluster?(Unit::Power::CLUSTER_ID).should be_true
    node.endpoint!(4_u16).get_cluster!(Unit::Topology).available_endpoints.should eq([2_u16, 3_u16])

    unit.info.node_label.should eq("Hot water")
    unit.info.unique_id.should eq(Unit.unique_id("fixture-heater"))
    unit.info.reachable?.should be_false
    device.product_id.should eq(0xE001_u16)
    device.software_version_string.should eq(EcoNetMatter::VERSION)
  ensure
    device.try &.shutdown!
  end

  it "queues writes for EcoNet, so a handler never waits on it" do
    heater = FakeHeater.new
    device = bridge([heater])
    unit = device.units.first
    home = unit.home_thermostat
    native = unit.heater_thermostat

    home.local_temperature.should eq(5800)
    write(device, home, Thermostat::ATTR_SYSTEM_MODE, TLV::Any.new(SystemMode::Off.value)).success?.should be_true
    native.system_mode.should eq(SystemMode::Off)
    unit.water_mode.current_mode.should eq(Unit::VACATION_ID)
    heater.mode_writes.should be_empty
    unit.apply_pending
    heater.mode_writes.should eq([Mode::Vacation])

    write(device, home, Thermostat::ATTR_SYSTEM_MODE, TLV::Any.new(SystemMode::Cool.value)).status.should eq(StatusCode::ConstraintError)
    write(device, native, Thermostat::ATTR_SYSTEM_MODE, TLV::Any.new(SystemMode::Heat.value)).success?.should be_true
    home.system_mode.should eq(SystemMode::Heat)

    write(device, home, Thermostat::ATTR_OCCUPIED_HEATING_SETPOINT, TLV::Any.new(5900_i16)).success?.should be_true
    native.occupied_heating_setpoint.should eq(5900)
    home.local_temperature.should eq(5900)
    write(device, home, Thermostat::ATTR_OCCUPIED_HEATING_SETPOINT, TLV::Any.new(8000_i16)).status.should eq(StatusCode::ConstraintError)
    unit.apply_pending
    heater.mode_writes.should eq([Mode::Vacation, Mode::Solar])
    heater.temperature_writes.should eq([59.0])
  ensure
    device.try &.shutdown!
  end

  it "rolls a change EcoNet rejects back to the heater's reported state" do
    heater = FakeHeater.new
    device = bridge([heater])
    unit = device.units.first
    heater.reject_commands = true

    write(device, unit.home_thermostat, Thermostat::ATTR_OCCUPIED_HEATING_SETPOINT, TLV::Any.new(6100_i16)).success?.should be_true
    unit.home_thermostat.occupied_heating_setpoint.should eq(6100)
    unit.apply_pending
    unit.home_thermostat.occupied_heating_setpoint.should eq(5800)
    unit.heater_thermostat.occupied_heating_setpoint.should eq(5800)
    heater.temperature_writes.should be_empty
  ensure
    device.try &.shutdown!
  end

  it "publishes EcoNet's reports, but not over a change that's on its way" do
    heater = FakeHeater.new
    device = bridge([heater])
    unit = device.units.first
    unit.online = true
    unit.info.reachable?.should be_true

    heater.report(heater.state.copy_with(mode: Mode::Solar, set_point_celsius: 57.5, running: true, running_state: "Compressor Running", hot_water_percentage: 33))
    unit.home_thermostat.occupied_heating_setpoint.should eq(5750)
    unit.home_thermostat.local_temperature.should eq(5750)
    unit.heater_thermostat.local_temperature.should be_nil
    unit.home_thermostat.thermostat_running_state.should eq(Thermostat::RelayState::Heat)
    unit.management.heat_demand.should eq(Unit::Management::HeatSource::HeatPump)
    unit.management.tank_percentage.should eq(33)

    write(device, unit.home_thermostat, Thermostat::ATTR_OCCUPIED_HEATING_SETPOINT, TLV::Any.new(6000_i16)).success?.should be_true
    # a report from before the change arrives while it's queued
    heater.report(heater.state.copy_with(set_point_celsius: 57.5))
    unit.home_thermostat.occupied_heating_setpoint.should eq(6000)
    unit.apply_pending
    heater.report(heater.state.copy_with(set_point_celsius: 57.5))
    unit.home_thermostat.occupied_heating_setpoint.should eq(6000)

    heater.report(heater.state.copy_with(connected: false))
    unit.reconcile(force: true)
    unit.info.reachable?.should be_false
  ensure
    device.try &.shutdown!
  end

  it "maps Water Heater Mode, and restores the previous mode after a boost" do
    heater = FakeHeater.new
    device = bridge([heater])
    unit = device.units.first

    change = device.with_protocol_lock { unit.water_mode.change_to_mode(Unit::WaterMode::ChangeToModeRequest.new(Mode::Default.value.to_u8)) }
    change.status.success?.should be_true
    unit.apply_pending
    heater.mode_writes.should eq([Mode::Default])

    management = unit.management
    rejected = Unit::Management::BoostInfo.new(60_u32, temporary_setpoint: 6100_i16)
    device.with_protocol_lock { management.boost(Unit::Management::BoostRequest.new(rejected)) }.success?.should be_false
    boost = Unit::Management::BoostInfo.new(60_u32)
    device.with_protocol_lock { management.boost(Unit::Management::BoostRequest.new(boost)) }.success?.should be_true
    management.boost_state.active?.should be_true
    device.with_protocol_lock { management.cancel_boost }.success?.should be_true
    management.boost_state.inactive?.should be_true
    unit.apply_pending
    heater.mode_writes.should eq([Mode::Default, Mode::HighDemand, Mode::Default])
  ensure
    device.try &.shutdown!
  end

  it "keeps each heater's endpoints when heaters are reordered, added or removed" do
    storage = Matter::Storage::Memory.new
    first = FakeHeater.new("serial-a", "Main house")
    second = FakeHeater.new("serial-b", "Granny flat")
    device = bridge([first, second], storage)
    device.unit("serial-a").try(&.endpoints.thermostat).should eq(2_u16)
    device.unit("serial-b").try(&.endpoints.thermostat).should eq(5_u16)
    device.record_structure.should be_false
    device.shutdown!

    device = bridge([second, first], storage)
    device.unit("serial-a").try(&.endpoints.thermostat).should eq(2_u16)
    device.unit("serial-b").try(&.endpoints.thermostat).should eq(5_u16)
    device.record_structure.should be_false
    device.shutdown!

    third = FakeHeater.new("serial-c", "Pool house")
    device = bridge([second, third], storage)
    device.unit("serial-a").should be_nil
    device.unit("serial-b").try(&.endpoints.thermostat).should eq(5_u16)
    device.unit("serial-c").try(&.endpoints.thermostat).should eq(8_u16)
    device.node.has_endpoint?(2_u16).should be_false
    version = device.basic_info.configuration_version
    device.record_structure.should be_true
    device.basic_info.configuration_version.should be > version
  ensure
    device.try &.shutdown!
  end

  it "reports the heaters unreachable while EcoNet doesn't answer" do
    heater = FakeHeater.new
    account = FakeAccount.new([heater])
    device = Bridge.new(account, Matter::Storage::Memory.new, port: 0)
    unit = device.units.first
    device.refresh.should be_true
    unit.info.reachable?.should be_true

    account.offline = true
    2.times { device.refresh }
    unit.info.reachable?.should be_true
    device.refresh.should be_false
    unit.info.reachable?.should be_false

    account.offline = false
    device.refresh.should be_true
    unit.info.reachable?.should be_true
  ensure
    device.try &.shutdown!
  end

  it "answers a controller while a slow command is on its way to EcoNet" do
    heater = FakeHeater.new
    heater.command_delay = 500.milliseconds
    device = bridge([heater])
    device.start
    device.running?.should be_true
    unit = device.units.first

    write(device, unit.home_thermostat, Thermostat::ATTR_OCCUPIED_HEATING_SETPOINT, TLV::Any.new(6000_i16)).success?.should be_true
    sleep 50.milliseconds # the worker is now sending it
    started = Time.instant
    write(device, unit.home_thermostat, Thermostat::ATTR_OCCUPIED_HEATING_SETPOINT, TLV::Any.new(6100_i16)).success?.should be_true
    (Time.instant - started).should be < 100.milliseconds
    sleep 1200.milliseconds
    heater.temperature_writes.should eq([60.0, 61.0])
  ensure
    device.try &.shutdown!
  end

  it "keeps the pairing code and each heater's energy total across restarts" do
    storage = Matter::Storage::Memory.new
    heaters = [FakeHeater.new("serial-a"), FakeHeater.new("serial-b")]
    device = bridge(heaters, storage)
    day = Time.utc(2026, 1, 2)
    report = {0 => 0.4, 1 => 0.65, 2 => 0.2}
    unit = (device.unit("serial-a") || fail "serial-a isn't bridged")

    unit.energy.record(report, day, day + 2.hours + 1.minute)
    unit.electrical_energy.cumulative_energy_imported.try(&.energy).should eq(400_000)
    unit.energy.record(report, day, day + 2.hours + 20.minutes)
    unit.electrical_energy.cumulative_energy_imported.try(&.energy).should eq(1_050_000)
    (device.unit("serial-b") || fail "serial-b isn't bridged").electrical_energy.cumulative_energy_imported.should be_nil
    pin = device.setup_pin
    device.shutdown!

    device = bridge(heaters, storage)
    device.setup_pin.should eq(pin)
    unit = (device.unit("serial-a") || fail "serial-a isn't bridged")
    unit.energy.record(report, day, day + 3.hours + 10.minutes)
    unit.electrical_energy.cumulative_energy_imported.try(&.energy).should eq(1_250_000)
    unit.electrical_energy.periodic_energy_imported.try(&.energy).should eq(200_000)
  ensure
    device.try &.shutdown!
  end

  it "keeps names within Matter's 32 byte limit" do
    Unit.label("  ").should eq("EcoNet water heater")
    Unit.label("Water heater in the downstairs laundry room").bytesize.should be <= 32
    Unit.unique_id("A" * 100).bytesize.should be <= 32
  end
end

require "../../src/econet_matter"

class FakeHeater < EcoNetMatter::Heater
  alias Mode = EcoNetMatter::Mode
  alias HeatSource = Matter::Cluster::WaterHeaterManagement::HeatSource

  getter serial_number : String
  getter name : String
  getter modes : Array(Mode) = [Mode::Off, Mode::Default, Mode::Solar, Mode::Vacation, Mode::HighDemand, Mode::PeakNoHeating]
  getter mode_writes = [] of Mode
  getter temperature_writes = [] of Float64
  property? reject_commands = false
  # how long each command takes to reach EcoNet
  property command_delay : Time::Span = Time::Span.zero
  property state : EcoNetMatter::HeaterState = EcoNetMatter::HeaterState.new(Mode::Solar, 58.0, false, "Not Running", 66)
  @updated : Proc(Nil)? = nil

  def initialize(@serial_number = "fixture-heater", @name = "Hot water")
  end

  def limits_celsius : Tuple(Float64, Float64)?
    {50.0, 70.0}
  end

  def heater_types : HeatSource
    HeatSource::HeatPump | HeatSource::ImmersionElement1
  end

  def on_update(&updated : -> Nil) : Nil
    @updated = updated
  end

  # EcoNet reporting a change over MQTT
  def report(state : EcoNetMatter::HeaterState) : Nil
    @state = state
    @updated.try &.call
  end

  def mode=(mode : Mode) : Nil
    sleep @command_delay unless @command_delay.zero?
    raise EcoNet::ConnectionError.new("Fixture is offline") if @reject_commands
    @mode_writes << mode
    @state = @state.copy_with(mode: mode)
  end

  def set_point_celsius=(value : Float64) : Nil
    sleep @command_delay unless @command_delay.zero?
    raise EcoNet::ConnectionError.new("Fixture is offline") if @reject_commands
    @temperature_writes << value
    @state = @state.copy_with(set_point_celsius: value)
  end

  def electrical_usage(day : Time) : Hash(Int32, Float64)?
    (0...24).to_h { |hour| {hour, 0.1} }
  end
end

class FakeAccount < EcoNetMatter::Account
  getter heaters : Array(EcoNetMatter::Heater)
  property? offline = false
  getter refreshes = 0
  getter? closed = false

  def initialize(heaters : Array(FakeHeater) = [FakeHeater.new])
    @heaters = heaters.map(&.as(EcoNetMatter::Heater))
  end

  def refresh : Nil
    raise EcoNet::ConnectionError.new("Fixture account is offline") if @offline
    @refreshes += 1
  end

  def subscribe : Nil
  end

  def close : Nil
    @closed = true
  end
end

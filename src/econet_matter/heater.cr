# The raw field behind `connected?`, to log what EcoNet reports
class EcoNet::Equipment
  def connected_field : JSON::Any?
    raw_field("@CONNECTED")
  end
end

module EcoNetMatter
  record HeaterState,
    mode : Mode,
    set_point_celsius : Float64?,
    running : Bool,
    running_state : String?,
    hot_water_percentage : Int32?,
    connected : Bool = true,
    # EcoNet's @CONNECTED field as it reported it, for the log
    connected_field : String? = nil

  # One water heater. The adapter boundary lets the bridge be exercised without
  # sending commands to a physical water heater.
  abstract class Heater
    abstract def serial_number : String
    abstract def name : String
    abstract def modes : Array(Mode)
    abstract def limits_celsius : Tuple(Float64, Float64)?
    abstract def heater_types : Matter::Cluster::WaterHeaterManagement::HeatSource
    abstract def state : HeaterState
    # Called whenever EcoNet reports a change, replacing any earlier callback
    abstract def on_update(&updated : -> Nil) : Nil
    abstract def mode=(mode : Mode) : Nil
    abstract def set_point_celsius=(value : Float64) : Nil
    abstract def electrical_usage(day : Time) : Hash(Int32, Float64)?
  end

  # The EcoNet account. Every heater on it shares one API session and one MQTT
  # subscription, so they're refreshed and subscribed together.
  abstract class Account
    abstract def heaters : Array(Heater)
    # Reads every heater's state from the API
    abstract def refresh : Nil
    # Connects the MQTT subscription that reports changes, if it isn't connected
    abstract def subscribe : Nil
    abstract def close : Nil
  end

  class EcoNetAccount < Account
    getter heaters : Array(Heater)

    def initialize(@client : EcoNet::Client)
      @heaters = @client.get_equipment.compact_map(&.as?(EcoNet::WaterHeater)).map { |heater| EcoNetHeater.new(heater).as(Heater) }
    end

    def self.login(email : String, password : String) : EcoNetAccount
      new(EcoNet::Client.login(email, password))
    end

    def refresh : Nil
      @client.refresh_equipment
    end

    def subscribe : Nil
      unless @client.subscribe
        raise EcoNet::ConnectionError.new("EcoNet has no equipment to subscribe to")
      end
    end

    def close : Nil
      @heaters.each { |heater| heater.as(EcoNetHeater).close }
      @client.unsubscribe
    end
  end

  class EcoNetHeater < Heater
    alias HeatSource = Matter::Cluster::WaterHeaterManagement::HeatSource

    # Nash is a heat pump with electric backup. Older EcoNet models use
    # "heatpumpWaterHeater" at the start of their model family identifier.
    NASH_MODEL = "nashWaterHeater"

    def initialize(@heater : EcoNet::WaterHeater)
    end

    def serial_number : String
      @heater.serial_number
    end

    def name : String
      @heater.device_name
    end

    def modes : Array(Mode)
      @heater.modes
    end

    def limits_celsius : Tuple(Float64, Float64)?
      @heater.set_point_limits_celsius
    end

    def heater_types : HeatSource
      model = @heater.generic_type.try(&.downcase) || ""
      if model == NASH_MODEL.downcase || model.starts_with?("heatpumpwaterheater")
        HeatSource::HeatPump | HeatSource::ImmersionElement1
      elsif model.includes?("electric")
        HeatSource::ImmersionElement1
      else
        HeatSource::Other
      end
    end

    def state : HeaterState
      HeaterState.new(@heater.mode, @heater.set_point_celsius,
        @heater.running?, @heater.running_state, @heater.tank_hot_water_availability, @heater.connected?,
        @heater.connected_field.try(&.to_json))
    end

    def on_update(&updated : -> Nil) : Nil
      @heater.on_update(&updated)
    end

    def close : Nil
      @heater.set_update_callback(nil)
    end

    def mode=(mode : Mode) : Nil
      @heater.mode = mode
    end

    def set_point_celsius=(value : Float64) : Nil
      @heater.set_point_celsius = value
    end

    def electrical_usage(day : Time) : Hash(Int32, Float64)?
      # EcoNet's report groups by civil day in the water heater's time zone.
      readings = @heater.get_energy_usage(day + 999.milliseconds, day.shift(days: 1) - 1.millisecond)
      readings if @heater.energy_type == "KWH"
    end
  end
end

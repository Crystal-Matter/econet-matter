module EcoNetMatter
  # One water heater, bridged as a device made of three endpoints:
  #
  # - a heating-only Thermostat, the device's own endpoint, which Apple Home
  #   shows. It carries Bridged Device Basic Information.
  # - the native Water Heater, with Water Heater Management and Water Heater
  #   Mode, for controllers that support it
  # - an Electrical Sensor with the heater's energy use
  #
  # Matter dispatches writes and commands while holding the node's protocol
  # lock, so a handler never waits on EcoNet. It updates the clusters, queues
  # the change and returns. The unit's worker fiber sends queued changes to
  # EcoNet, and publishes what EcoNet reports under the protocol lock. A change
  # EcoNet rejects is rolled back to the heater's reported state.
  class Unit
    alias Management = Matter::Cluster::WaterHeaterManagement
    alias WaterMode = Matter::Cluster::WaterHeaterMode
    alias Power = Matter::Cluster::ElectricalPowerMeasurement
    alias Topology = Matter::Cluster::PowerTopology
    alias Info = Matter::Cluster::BridgedDeviceBasicInformation
    alias SystemMode = Matter::Cluster::Thermostat::SystemMode

    record Endpoints, thermostat : UInt16, water_heater : UInt16, electrical : UInt16 do
      def to_a : Array(UInt16)
        [thermostat, water_heater, electrical]
      end
    end

    # A change waiting to be sent to EcoNet
    record Change, mode : Mode? = nil, set_point : Int16? = nil, boost : Bool = false

    VENDOR_NAME  = "Rheem"
    PRODUCT_NAME = "EcoNet Water Heater"

    VACATION_ID     =            0_u8
    VENDOR_TAG_BASE =      0x8000_u16
    MW_PER_WATT     =           1_000
    MAX_POWER_MW    = 100_000_000_i64

    # Changes waiting for EcoNet, further changes are refused
    QUEUE_SIZE = 16
    # How often the worker reads the power meter file
    POLL_TICK = 5.seconds
    # EcoNet takes a few seconds to report a change back. Until then its reports
    # still hold the old settings, so they aren't shown for this long after a change.
    SETTLE_PERIOD = 20.seconds
    # Matter's limit for labels and names
    LABEL_LIMIT = 32

    HEAT_MODE_RECORD = "heating_mode"
    BOOST_RECORD     = "boost"

    getter heater : Heater
    getter endpoints : Endpoints
    getter home_thermostat : Thermostat
    getter heater_thermostat : Thermostat
    getter management : Management
    getter water_mode : WaterMode
    getter power : Power
    getter electrical_energy : Energy::Cluster
    getter energy : Energy
    getter info : Info
    getter thermostat_clusters : Array(Matter::Cluster::Base)
    getter water_heater_clusters : Array(Matter::Cluster::Base)
    getter electrical_clusters : Array(Matter::Cluster::Base)

    @changes = Channel(Change).new(QUEUE_SIZE)
    @pending = 0
    @settle_until : Time::Instant? = nil
    @online = false
    # what was last logged about the heater's reachability
    @reachability : String? = nil
    @boost_previous : Mode? = nil
    @boost_target : Mode? = nil
    @boost_confirmed = false
    @thermostats : Tuple(Thermostat, Thermostat)
    @mode_choices : Hash(UInt8, Mode)
    @heat_mode : Mode
    @reported_running : Bool
    @current_mode_id : UInt8

    def initialize(@heater : Heater, @device : Matter::Device, @storage : Matter::Storage::Backend,
                   @endpoints : Endpoints, *, @power_watts : Proc(Float64?)? = nil)
      options = @heater.modes
      unless options.includes?(Mode::Vacation)
        raise ArgumentError.new("#{description} doesn't have a Vacation or Holiday mode, which Off needs")
      end
      active = options.select { |mode| heating_mode?(mode) }.uniq!
      raise ArgumentError.new("#{description} has no heating mode") if active.empty?
      @mode_choices = {VACATION_ID => Mode::Vacation}
      options.each do |mode|
        next if mode.in?(Mode::Unknown, Mode::Off, Mode::Vacation)
        @mode_choices[mode.value.to_u8] = mode
      end

      state = @heater.state
      @reported_running = state.running
      matter_limits, target = initial_temperature(state)
      @boost_previous = read_mode(BOOST_RECORD, "previous")
      @boost_target = read_mode(BOOST_RECORD, "target")
      @heat_mode = initial_heat_mode(active, @boost_previous || state.mode)
      @current_mode_id = mode_id(state.mode) || @heat_mode.value.to_u8

      write_mode = ->(mode : SystemMode) { change_system_mode(mode) }
      write_setpoint = ->(value : Int16) { change_setpoint(value) }
      @home_thermostat = Thermostat.new(@endpoints.thermostat, matter_limits, target, write_mode, write_setpoint,
        display_target_as_temperature: true)
      @heater_thermostat = Thermostat.new(@endpoints.water_heater, matter_limits, target, write_mode, write_setpoint)
      @thermostats = {@home_thermostat, @heater_thermostat}

      thermostat_endpoint = Matter::DataType::EndpointNumber.new(@endpoints.thermostat)
      heater_endpoint = Matter::DataType::EndpointNumber.new(@endpoints.water_heater)
      electrical_endpoint = Matter::DataType::EndpointNumber.new(@endpoints.electrical)

      @info = Info.new(thermostat_endpoint, reachable: false, vendor_name: VENDOR_NAME, product_name: PRODUCT_NAME,
        node_label: Unit.label(@heater.name), serial_number: (@heater.serial_number if @heater.serial_number.bytesize <= LABEL_LIMIT),
        unique_id: Unit.unique_id(@heater.serial_number), configuration_version: 1_u32,
        software_version: SOFTWARE_VERSION, software_version_string: VERSION)

      tank = state.hot_water_percentage
      @management = Management.new(heater_endpoint, heater_types: @heater.heater_types,
        feature_map: tank ? Management::Feature::TankPercent : Management::Feature::None,
        tank_percentage: tank.try(&.clamp(0, 100).to_u8) || 0_u8)
      @water_mode = WaterMode.new(heater_endpoint, mode_options, @current_mode_id)
      @power = Power.new(electrical_endpoint, feature_map: Power::Feature::AlternatingCurrent,
        power_mode: Power::PowerMode::AC,
        accuracy: [accuracy(Power::MeasurementType::ActivePower, MAX_POWER_MW)])
      @electrical_energy = Energy::Cluster.new(electrical_endpoint,
        feature_map: Energy::Cluster::Feature::ImportedEnergy | Energy::Cluster::Feature::PeriodicEnergy | Energy::Cluster::Feature::CumulativeEnergy,
        accuracy: accuracy(Power::MeasurementType::ElectricalEnergy, Energy::Measurement::MEASUREMENT_LIMIT))
      @energy = Energy.new(@storage, @electrical_energy, record_id("energy"))

      @thermostat_clusters = [
        @home_thermostat, @info,
        Matter::Cluster::Identify.new(thermostat_endpoint),
        Matter::Cluster::Groups.new(thermostat_endpoint),
      ] of Matter::Cluster::Base
      @water_heater_clusters = [@heater_thermostat, @management, @water_mode] of Matter::Cluster::Base
      @electrical_clusters = [
        @power, @electrical_energy,
        Topology.new(electrical_endpoint, feature_map: Topology::Feature::SetTopology,
          available_endpoints: [@endpoints.thermostat, @endpoints.water_heater]),
      ] of Matter::Cluster::Base

      @water_mode.on_change_to_mode { |id| change_water_mode(id) }
      @management.on_boost { |boost| start_boost(boost) }
      @management.on_cancel_boost { cancel_boost }
      @heater.on_update { reconcile }
    end

    # The bridged device's name, at most 32 bytes
    def self.label(name : String) : String
      label = name.strip
      label = "EcoNet water heater" if label.empty?
      while label.bytesize > LABEL_LIMIT
        label = label[0...-1]
      end
      label
    end

    # A stable ID for the heater, at most 32 bytes
    def self.unique_id(serial_number : String) : String
      "econet-#{Digest::SHA256.hexdigest(serial_number)[0, 25]}"
    end

    def description : String
      "EcoNet water heater #{@heater.name.inspect}"
    end

    # What controllers cache about this heater: if it changes, they must read it again
    def fingerprint : String
      limits = {@home_thermostat.min_heat_setpoint_limit, @home_thermostat.max_heat_setpoint_limit}
      "#{@endpoints.to_a.join('/')}:#{@mode_choices.keys.join('.')}:#{limits.join('-')}:#{@management.feature_map.value}:#{@management.heater_types.value}"
    end

    # Sends queued changes to EcoNet and reads the power meter until *stop* closes
    def run(stop : Channel(Nil)) : Nil
      loop do
        select
        when stop.receive?
          break
        when change = @changes.receive
          apply(change)
        when timeout(POLL_TICK)
          poll_power
          if (settle = @settle_until) && Time.instant >= settle
            @settle_until = nil
            reconcile
          end
        end
      end
    rescue error
      Log.error(exception: error) { "#{description} stopped" }
    end

    # Applies every queued change now
    def apply_pending : Nil
      loop do
        select
        when change = @changes.receive
          apply(change)
        else
          break
        end
      end
    end

    # Whether the bridge has a working connection to EcoNet
    def online=(online : Bool) : Nil
      @device.with_protocol_lock do
        @online = online
        update_reachable(@heater.state)
      end
    end

    # Publishes what EcoNet last reported, unless a change of ours is on its way
    def reconcile(*, force : Bool = false) : Nil
      @device.with_protocol_lock do
        next unless force || (@pending.zero? && @settle_until.nil?)
        report(@heater.state)
      end
    end

    # Reads today's energy use, and yesterday's until EcoNet has closed it
    def poll_energy(now : Time) : Nil
      today = now.at_beginning_of_day
      if @energy.last_end.try { |ending| ending < today } != false
        yesterday = today.shift(days: -1)
        if readings = @heater.electrical_usage(yesterday)
          @device.with_protocol_lock { @energy.record(readings, yesterday, now) }
        end
        # Keep the last hour of yesterday eligible until the cloud closes it.
        return if now < today + Energy::REPORT_DELAY
      end
      if readings = @heater.electrical_usage(today)
        @device.with_protocol_lock { @energy.record(readings, today, now) }
      end
    rescue error : EcoNet::Error | IO::Error
      Log.warn { "#{description}: energy poll failed (#{error.class})" }
    end

    # A boost left over from before a restart: the bridge can't time it any
    # more, so the heater goes back to the mode it had before
    def recover_boost : Nil
      @device.with_protocol_lock do
        next unless (previous = @boost_previous) && @management.boost_state.inactive?
        if @heater.state.mode == @boost_target
          Log.info { "#{description}: ending a boost from before the restart" }
          queue_mode(previous)
        else
          clear_boost
        end
      end
    end

    # Puts the heater back in its mode from before a boost, when the bridge stops
    def finish_boost : Nil
      return unless previous = @boost_previous
      @heater.mode = previous
      @storage.delete(STORAGE_COLLECTION, record_id(BOOST_RECORD))
    rescue error : EcoNet::Error | IO::Error | ArgumentError
      Log.warn { "#{description}: couldn't end the boost (#{error.class}), it ends when the bridge starts again" }
    end

    private def apply(change : Change) : Nil
      if mode = change.mode
        @heater.mode = mode
        Log.info { "#{description}: mode set to #{mode}" }
      end
      if target = change.set_point
        @heater.set_point_celsius = Thermostat.celsius(target)
        Log.info { "#{description}: target set to #{Thermostat.celsius(target)}°C" }
      end
      @device.with_protocol_lock do
        @pending -= 1
        @settle_until = Time.instant + SETTLE_PERIOD
      end
    rescue error : EcoNet::Error | IO::Error | ArgumentError
      Log.warn { "#{description}: EcoNet didn't accept a change (#{error.message || error.class})" }
      @device.with_protocol_lock do
        @pending -= 1
        clear_boost if change.boost && @boost_target == change.mode
        reconcile(force: true)
      end
    end

    # Called with the protocol lock held. Returns false when the queue is full.
    private def enqueue(change : Change) : Bool
      select
      when @changes.send(change)
        @pending += 1
        true
      else
        Log.warn { "#{description} has too many changes waiting, refusing another" }
        false
      end
    end

    private def initial_temperature(state : HeaterState) : Tuple(Tuple(Int16, Int16), Int16)
      min_temp, max_temp = @heater.limits_celsius || raise ArgumentError.new("EcoNet didn't supply #{description}'s temperature limits")
      unless min_temp.finite? && max_temp.finite? && -50 <= min_temp <= max_temp <= 100
        raise ArgumentError.new("EcoNet supplied invalid temperature limits for #{description}")
      end
      target = state.set_point_celsius || raise ArgumentError.new("EcoNet didn't supply #{description}'s target temperature")
      raise ArgumentError.new("EcoNet supplied an invalid target temperature for #{description}") unless target.finite?
      limits = {Thermostat.centi_degrees(min_temp), Thermostat.centi_degrees(max_temp)}
      {limits, Thermostat.centi_degrees(target.clamp(min_temp, max_temp))}
    end

    private def initial_heat_mode(active : Array(Mode), current : Mode) : Mode
      return current if active.includes?(current)
      saved = read_mode(HEAT_MODE_RECORD, "mode")
      return saved if saved && active.includes?(saved)
      [Mode::Default, Mode::EnergySaving, Mode::HeatPumpOnly].find { |mode| active.includes?(mode) } || active.first
    end

    private def reconcile_boost(mode : Mode) : Nil
      return unless @boost_previous
      if mode == @boost_target
        @boost_confirmed = true
      elsif @boost_confirmed && !mode.unknown?
        clear_boost
      end
    end

    private def change_system_mode(mode : SystemMode) : Status
      target = mode.off? ? Mode::Vacation : @heat_mode
      # Heat while already heating keeps the heater's current mode
      return Status.success if !mode.off? && heating_mode?(@mode_choices[@current_mode_id])
      queue_mode(target)
    end

    private def change_water_mode(id : UInt8) : WaterMode::ChangeToModeResponse
      target = @mode_choices[id]?
      return WaterMode::ChangeToModeResponse.new(WaterMode::ModeStatus::UnsupportedMode) unless target
      if queue_mode(target).success?
        WaterMode::ChangeToModeResponse.new(WaterMode::ModeStatus::Success)
      else
        WaterMode::ChangeToModeResponse.new(WaterMode::ModeStatus::GenericFailure, "Too many changes are waiting for EcoNet")
      end
    end

    private def queue_mode(target : Mode, *, boost : Bool = false) : Status
      return Status.constraint_error unless target.vacation? || @mode_choices.has_value?(target)
      return Status.busy unless enqueue(Change.new(mode: target, boost: boost))
      clear_boost if @boost_previous && !boost
      remember_mode(target) if heating_mode?(target)
      report_mode(target.vacation? ? VACATION_ID : target.value.to_u8)
      Status.success
    end

    private def change_setpoint(target : Int16) : Status
      return Status.busy unless enqueue(Change.new(set_point: target))
      report_setpoint(target)
      Status.success
    end

    private def start_boost(boost : Management::BoostInfo) : Status
      target = @mode_choices.values.find(&.in?(Mode::HighDemand, Mode::Performance))
      return Status.unsupported_command unless target
      if {boost.one_shot, boost.emergency_boost, boost.temporary_setpoint, boost.target_percentage, boost.target_reheat}.any? { |option| option }
        return Status.constraint_error
      end
      previous = @boost_previous || @mode_choices[@current_mode_id]
      @storage.write(STORAGE_COLLECTION, record_id(BOOST_RECORD), Matter::Storage::Document{
        "previous" => previous.value.to_i64, "target" => target.value.to_i64,
      })
      status = queue_mode(target, boost: true)
      if status.success?
        @boost_previous = previous
        @boost_target = target
      elsif @boost_previous.nil?
        @storage.delete(STORAGE_COLLECTION, record_id(BOOST_RECORD))
      end
      status
    end

    private def cancel_boost : Status
      return Status.success unless previous = @boost_previous
      queue_mode(previous)
    end

    private def clear_boost : Nil
      @storage.delete(STORAGE_COLLECTION, record_id(BOOST_RECORD))
      @boost_previous = @boost_target = nil
      @boost_confirmed = false
      @management.finish_boost
    end

    private def report(state : HeaterState) : Nil
      update_reachable(state)
      @reported_running = state.running
      reconcile_boost(state.mode)
      if id = mode_id(state.mode)
        @current_mode_id = id
        remember_mode(state.mode) if heating_mode?(state.mode) && @boost_previous.nil?
      end
      report_mode(@current_mode_id)
      if (target = state.set_point_celsius) && target.finite? && -50 <= target <= 100
        report_setpoint(Thermostat.centi_degrees(target))
      end
      report_heat_demand(state)
      if @management.feature_map.tank_percent? && (percent = state.hot_water_percentage)
        @management.report_tank_percentage(percent.clamp(0, 100).to_u8)
      end
    end

    # Reachable while EcoNet answers and reports the heater as connected. A
    # change is logged with its reason.
    private def update_reachable(state : HeaterState) : Nil
      reachable = @online && state.connected
      reason = if reachable
                 "is reachable"
               elsif !@online
                 "isn't reachable: EcoNet isn't answering"
               else
                 "isn't reachable: EcoNet reports it as disconnected (@CONNECTED is #{state.connected_field || "missing"})"
               end
      @info.reachable = reachable
      return if reason == @reachability
      @reachability = reason
      if reachable
        Log.info { "#{description} #{reason}" }
      else
        Log.warn { "#{description} #{reason}" }
      end
    end

    private def report_setpoint(target : Int16) : Nil
      @thermostats.each(&.report_setpoint(target))
    end

    private def report_mode(id : UInt8) : Nil
      @current_mode_id = id
      @water_mode.report_current_mode(id)
      heating_enabled = heating_mode?(@mode_choices[id])
      @thermostats.each { |cluster| cluster.report_mode(heating_enabled, heating_enabled && @reported_running) }
    end

    private def report_heat_demand(state : HeaterState) : Nil
      source = Management::HeatSource::None
      if state.running
        supported = @management.heater_types
        running = state.running_state.try(&.downcase) || ""
        source = if supported.heat_pump? && running.includes?("compressor")
                   Management::HeatSource::HeatPump
                 elsif supported.immersion_element1? && running.includes?("element")
                   Management::HeatSource::ImmersionElement1
                 else
                   supported
                 end
      end
      @management.report_heat_demand(source)
    end

    private def poll_power : Nil
      return unless meter = @power_watts
      value = meter.call
      watts = if value && value.finite? && 0 <= value <= MAX_POWER_MW / MW_PER_WATT
                (value * MW_PER_WATT).round.to_i64
              end
      @device.with_protocol_lock { @power.active_power = watts }
    rescue error
      @device.with_protocol_lock { @power.active_power = nil }
      Log.warn { "#{description}: power meter read failed (#{error.class})" }
    end

    private def mode_id(mode : Mode) : UInt8?
      return if mode.unknown?
      return VACATION_ID if mode.off? || mode.vacation?
      id = mode.value.to_u8
      id if @mode_choices.has_key?(id)
    end

    private def heating_mode?(mode : Mode) : Bool
      !mode.in?(Mode::Unknown, Mode::Vacation, Mode::Off, Mode::PeakNoHeating, Mode::ShoulderNoHeating, Mode::NoHeatingOff)
    end

    private def mode_options : Array(WaterMode::ModeOption)
      @mode_choices.map do |id, mode|
        if mode.vacation?
          tags = [WaterMode::ModeTag.new(WaterMode::Tag::Off), WaterMode::ModeTag.new(WaterMode::Tag::Vacation)]
          WaterMode::ModeOption.new("Vacation", id, tags)
        else
          tags = [
            WaterMode::ModeTag.new(heating_mode?(mode) ? WaterMode::Tag::Manual : WaterMode::Tag::Off),
            WaterMode::ModeTag.new(VENDOR_TAG_BASE + id, Bridge::VENDOR_ID),
          ]
          if mode.in?(Mode::HighDemand, Mode::Performance)
            tags << WaterMode::ModeTag.new(WaterMode::Tag::Quick)
          elsif mode.in?(Mode::EnergySaving, Mode::OffPeak, Mode::Solar)
            tags << WaterMode::ModeTag.new(WaterMode::Tag::LowEnergy)
          end
          label = mode.to_s.underscore.split('_').join(' ', &.capitalize)
          WaterMode::ModeOption.new(label, id, tags)
        end
      end
    end

    private def accuracy(type : Power::MeasurementType, maximum : Int64) : Power::Accuracy
      # The cloud and optional meter do not declare a metrological calibration.
      range = Energy::Measurement::AccuracyRange.new(0_i64, maximum, percent_max: Energy::Measurement::PERCENT_LIMIT)
      Power::Accuracy.new(type, false, 0_i64, maximum, [range])
    end

    # Each heater's records are kept apart by its serial number
    private def record_id(name : String) : String
      "#{name}:#{@heater.serial_number}"
    end

    private def read_mode(record : String, key : String) : Mode?
      value = @storage.read(STORAGE_COLLECTION, record_id(record)).try(&.[key]?).as?(Int64)
      Mode.from_value?(value) if value
    end

    private def remember_mode(mode : Mode) : Nil
      if read_mode(HEAT_MODE_RECORD, "mode") != mode
        @storage.write(STORAGE_COLLECTION, record_id(HEAT_MODE_RECORD), Matter::Storage::Document{"mode" => mode.value.to_i64})
      end
      @heat_mode = mode
    end
  end
end

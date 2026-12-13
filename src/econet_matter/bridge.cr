module EcoNetMatter
  # A Matter bridge for the water heaters on one EcoNet account. Each heater is
  # a bridged device under the aggregator on endpoint 1, see `Unit`.
  class Bridge < Matter::Device
    # Matter::Device has its own Log, the bridge's messages are its own
    Log = EcoNetMatter::Log

    AGGREGATOR_ENDPOINT = 1_u16
    VENDOR_ID           = Matter::SetupPayload::TEST_VENDOR_ID_MINIMUM
    PRODUCT_ID          = 0xE001_u16

    WATER_HEATER_TYPE = 0x050F_u32
    ELECTRICAL_TYPE   = 0x0510_u32

    # Bump when a release changes a heater's device types, clusters, features or
    # fixed attributes, so controllers read the bridge again
    STRUCTURE_REVISION = 1

    # How often every heater's state is read from the API. MQTT reports
    # changes as they happen, this catches anything it missed.
    REFRESH_PERIOD = 1.minute
    ENERGY_PERIOD  = 5.minutes
    # Consecutive failed refreshes before the heaters are reported unreachable
    UNREACHABLE_AFTER = 3

    IDENTITY_RECORD  = "identity"
    LAYOUT_RECORD    = "endpoints"
    STRUCTURE_RECORD = "structure"

    OLD_STATE_WARNING = "This Matter state is from econet-matter 0.1, which wasn't a bridge. " \
                        "Remove the water heater from your home app and pair the bridge again"

    private record Identity, discriminator : UInt16, pin : UInt32, unique_id : String

    endpoint AGGREGATOR_ENDPOINT, device_type: Matter::DeviceType::AGGREGATOR

    getter units = [] of Unit

    @identity : Identity
    @bridge_storage : Matter::Storage::Backend
    @stop = Channel(Nil).new
    @workers = [] of Channel(Nil)
    @shutdown_started = Atomic(Bool).new(false)
    @failed_refreshes = 0

    # *power_watts* reads a meter for the heater with serial number *power_serial*
    def initialize(@account : Account, storage : Matter::Storage::Backend,
                   *, port : Int32 = DEFAULT_PORT, ip_addresses : Array(Socket::IPAddress)? = nil,
                   power_watts : Proc(Float64?)? = nil, power_serial : String? = nil)
      storage.open
      @bridge_storage = storage
      @identity = load_identity(storage)
      super(storage, ip_addresses: ip_addresses, port: port)
      configure_units(power_watts, power_serial)
    end

    def device_name : String
      "EcoNet Matter Bridge"
    end

    def vendor_name : String
      "Crystal Matter"
    end

    def primary_device_type_id : UInt32
      Matter::DeviceType::ROOT_NODE
    end

    def vendor_id : UInt16
      VENDOR_ID
    end

    def product_id : UInt16
      PRODUCT_ID
    end

    def software_version : UInt32
      SOFTWARE_VERSION
    end

    def software_version_string : String
      VERSION
    end

    def discriminator : UInt16
      @identity.discriminator
    end

    def setup_pin : UInt32
      @identity.pin
    end

    def unique_id : String
      @identity.unique_id
    end

    def setup_code : String
      Matter::SetupPayload.generate_manual_code(discriminator, setup_pin)
    end

    def qr_code_payload : String
      Matter::SetupPayload::QRCode.generate_qr_code(discriminator, setup_pin, vendor_id, product_id,
        capabilities: Matter::SetupPayload::QRCode::DiscoveryCapability::OnNetwork)
    end

    def running? : Bool
      @started && !@stop.closed?
    end

    def unit(serial_number : String) : Unit?
      @units.find { |unit| unit.heater.serial_number == serial_number }
    end

    protected def started_commissioning_mode : Nil
      payload = qr_code_payload
      puts "Matter QR payload: #{payload}"
      puts "Matter manual pairing code: #{setup_code}"
      Goban::QR.encode_string(payload, Goban::ECC::Level::Low).print_to_console if STDOUT.tty?
      STDOUT.flush
    end

    protected def started_operational_mode : Nil
      Log.info { "Paired with #{fabric_table.size} controller(s)" }
    end

    # Bumps ConfigurationVersion when the endpoints, or what controllers cache
    # about them, differ from the last run. They're rebuilt before the bridge
    # starts, when the library doesn't count changes itself. Returns true when
    # it bumped, a new bridge has nothing for controllers to read again.
    def record_structure : Bool
      fingerprint = "#{STRUCTURE_REVISION};#{@units.map(&.fingerprint).sort!.join(';')}"
      stored = @bridge_storage.read(STORAGE_COLLECTION, STRUCTURE_RECORD).try { |record| record["fingerprint"]?.as?(String) }
      return false if stored == fingerprint

      basic_info.increase_configuration_version if stored
      @bridge_storage.write(STORAGE_COLLECTION, STRUCTURE_RECORD, Matter::Storage::Document{"fingerprint" => fingerprint})
      !stored.nil?
    end

    protected def on_started : Nil
      if record_structure
        Log.info { "The bridged heaters changed, ConfigurationVersion is now #{basic_info.configuration_version}" }
      end
      @units.each do |unit|
        start_worker(unit.description) { unit.run(@stop) }
      end
      start_worker("EcoNet account") { poll }
    end

    def shutdown! : Nil
      return if @shutdown_started.swap(true)
      begin
        @stop.close
        @workers.each(&.receive?)
        @units.each(&.finish_boost)
      rescue error
        Log.warn { "EcoNet shutdown failed (#{error.class})" }
      ensure
        begin
          @account.close
        rescue error
          Log.warn { "Couldn't close the EcoNet connection (#{error.class})" }
        ensure
          super
        end
      end
    end

    # Reads every heater from the API, keeps the MQTT subscription connected and
    # publishes the results. Returns whether EcoNet answered.
    def refresh : Bool
      begin
        @account.refresh
        @account.subscribe
        if @failed_refreshes >= UNREACHABLE_AFTER
          Log.info { "EcoNet is answering again" }
        end
        @failed_refreshes = 0
      rescue error : EcoNet::Error | IO::Error
        @failed_refreshes += 1
        if @failed_refreshes == UNREACHABLE_AFTER
          Log.warn { "EcoNet hasn't answered #{@failed_refreshes} times in a row, the heaters are unreachable (#{error.message || error.class})" }
        else
          Log.debug { "EcoNet refresh failed (#{error.message || error.class})" }
        end
      end
      online = @failed_refreshes < UNREACHABLE_AFTER
      @units.each do |unit|
        unit.online = online
        unit.reconcile
      end
      @failed_refreshes.zero?
    end

    private def poll : Nil
      next_energy = Time.instant
      recovered = false
      until @stop.closed?
        if refresh && !recovered
          @units.each(&.recover_boost)
          recovered = true
        end
        if Time.instant >= next_energy
          @units.each(&.poll_energy(Time.local))
          next_energy = Time.instant + ENERGY_PERIOD
        end
        select
        when @stop.receive?
          break
        when timeout(REFRESH_PERIOD)
        end
      end
    rescue error
      Log.error(exception: error) { "EcoNet polling stopped" }
    end

    private def start_worker(name : String, &block : ->) : Nil
      done = Channel(Nil).new
      @workers << done
      spawn(name: name) do
        block.call
      ensure
        done.close
      end
    end

    # Builds each heater's endpoints. Their numbers are kept in storage by serial
    # number, so a heater keeps its endpoints across restarts and home controllers
    # keep its room and automations. Numbers aren't reused for another heater.
    private def configure_units(power_watts : Proc(Float64?)?, power_serial : String?) : Nil
      layout = @bridge_storage.read(STORAGE_COLLECTION, LAYOUT_RECORD) || Matter::Storage::Document.new
      next_number = layout["next"]?.as?(Int64) || (AGGREGATOR_ENDPOINT + 1).to_i64
      heaters = @account.heaters.sort_by(&.serial_number)
      present = heaters.map(&.serial_number).to_set
      layout.reject! { |key, _| key != "next" && !present.includes?(key) }

      heaters.each do |heater|
        numbers = layout[heater.serial_number]?.as?(Array(Matter::Storage::Type)).try(&.compact_map(&.as?(Int64)))
        unless numbers && numbers.size == 3
          numbers = [next_number, next_number + 1, next_number + 2]
          next_number += 3
          layout[heater.serial_number] = numbers.map(&.as(Matter::Storage::Type))
        end
        endpoints = Unit::Endpoints.new(numbers[0].to_u16, numbers[1].to_u16, numbers[2].to_u16)
        meter = power_watts if power_serial.nil? || power_serial == heater.serial_number
        begin
          add_unit(Unit.new(heater, self, @bridge_storage, endpoints, power_watts: meter))
        rescue error : ArgumentError | Matter::ConfigurationError
          Log.error { "Skipping EcoNet water heater #{heater.name.inspect}: #{error.message}" }
        end
      end
      layout["next"] = next_number
      @bridge_storage.write(STORAGE_COLLECTION, LAYOUT_RECORD, layout)
    end

    private def add_unit(unit : Unit) : Nil
      endpoints = unit.endpoints
      added = add_endpoint(endpoints.thermostat, [Matter::DeviceType::THERMOSTAT, Matter::DeviceType::BRIDGED_NODE],
        unit.thermostat_clusters, notify_subscribers: false, parent_endpoint: AGGREGATOR_ENDPOINT) &&
              add_endpoint(endpoints.water_heater, [WATER_HEATER_TYPE], unit.water_heater_clusters,
                notify_subscribers: false, parent_endpoint: endpoints.thermostat) &&
              add_endpoint(endpoints.electrical, [ELECTRICAL_TYPE], unit.electrical_clusters,
                notify_subscribers: false, parent_endpoint: endpoints.thermostat)
      raise Matter::ConfigurationError.new("endpoints #{endpoints.to_a.join(", ")} are already in use") unless added
      @units << unit
      Log.info { "Bridging #{unit.description} on endpoints #{endpoints.to_a.join(", ")}" }
    end

    private def load_identity(storage : Matter::Storage::Backend) : Identity
      if record = storage.read(STORAGE_COLLECTION, IDENTITY_RECORD)
        Log.warn { OLD_STATE_WARNING } if record.has_key?("heater")
        return Identity.new(record["discriminator"].as(Int64).to_u16, record["pin"].as(Int64).to_u32,
          record["unique_id"].as(String))
      end

      identity = Identity.new(Matter::SetupPayload.generate_random_discriminator,
        Matter::SetupPayload.generate_random_pin, Matter::SetupPayload.generate_unique_id)
      storage.write(STORAGE_COLLECTION, IDENTITY_RECORD, Matter::Storage::Document{
        "discriminator" => identity.discriminator.to_i64, "pin" => identity.pin.to_i64,
        "unique_id" => identity.unique_id,
      })
      identity
    end
  end
end

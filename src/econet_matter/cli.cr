module EcoNetMatter
  module CLI
    DEFAULT_STORAGE    = "data/econet-matter.yml"
    POWER_FILE_MAX_AGE = 2.minutes

    private STARTUP_RETRY_DELAY     = 5.seconds
    private RATE_LIMIT_RETRY_DELAY  = 1.minute
    private MAX_STARTUP_RETRY_DELAY = 5.minutes
    private NETWORK_RETRY_INTERVAL  = 1.second

    HELP = <<-TEXT
      Usage: econet-matter [--version]

      Bridges the water heaters on an EcoNet account to Matter.

      Required environment variables
        ECONET_EMAIL            EcoNet account email
        ECONET_PASSWORD         EcoNet account password

      Optional environment variables
        ECONET_SERIAL_NUMBERS   Bridge only these heaters, serial numbers separated by commas
                                (default: every water heater on the account)
        ECONET_POWER_FILE       File containing a heater's current power in watts, used
                                when the bridge has one heater
        MATTER_STORAGE_FILE     Pairing and energy state (default: #{DEFAULT_STORAGE})
        MATTER_PORT             Matter UDP port (default: #{Matter::Device::DEFAULT_PORT})
        TZ                      The heaters' time zone, EcoNet reports energy by day
        LOG_LEVEL               Minimum log level (default: info)
      TEXT

    def self.run(args : Array(String) = ARGV) : Int32
      case args
      when ["--help"], ["-h"]
        puts HELP
        0
      when ["--version"]
        puts VERSION
        0
      when [] of String
        serve
      else
        STDERR.puts "econet-matter: Use --help for configuration"
        2
      end
    end

    # Runs the bridge until it's stopped
    def self.serve : Int32
      configure_logging(::Log::Severity.parse(ENV["LOG_LEVEL"]? || "info"), ::Log::IOBackend.new)
      Log.info { "econet-matter #{VERSION}" }

      email = required_env("ECONET_EMAIL")
      password = required_env("ECONET_PASSWORD")
      storage_path = ENV["MATTER_STORAGE_FILE"]? || DEFAULT_STORAGE
      port = parse_port(ENV["MATTER_PORT"]?)
      meter = power_reader(ENV["ECONET_POWER_FILE"]?.presence)
      serials = serial_numbers(ENV["ECONET_SERIAL_NUMBERS"]?.presence || ENV["ECONET_SERIAL_NUMBER"]?.presence)

      stop = Channel(Nil).new
      Process.on_terminate { stop.close }
      account = connect_with_backoff(stop) { EcoNetAccount.login(email, password) }
      return 0 if stop.closed? || account.nil?

      heaters = select_heaters(account, serials)
      meter, power_serial = power_meter(meter, heaters)
      return 0 unless ip_addresses = wait_for_network(stop)

      Dir.mkdir_p(File.dirname(storage_path), mode: 0o700)
      storage = Matter::Storage::YamlFile.new(storage_path)
      bridge = Bridge.new(FilteredAccount.new(account, heaters), storage, port: port, ip_addresses: ip_addresses,
        power_watts: meter, power_serial: power_serial)
      raise ArgumentError.new("None of the account's water heaters can be bridged") if bridge.units.empty?
      run_bridge(bridge, stop)
    rescue error : EcoNet::InvalidCredentialsError | ArgumentError
      STDERR.puts "econet-matter: #{error.message}"
      return 1 unless stop

      # Keep the container from restarting and authenticating with the same settings.
      STDERR.puts "econet-matter: Startup paused. Correct the settings and restart."
      stop.receive?
      0
    rescue error : EcoNet::Error | Matter::Error | IO::Error
      STDERR.puts "econet-matter: #{error.message}"
      1
    ensure
      bridge.try &.shutdown!
      stop.try &.close
      storage.try { |backend| backend.close if backend.open? }
    end

    private def self.run_bridge(bridge : Bridge, stop : Channel(Nil)) : Int32
      return 0 if stop.closed?
      bridge.start
      return stop.closed? ? 0 : 1 unless bridge.running?
      spawn do
        stop.receive?
        bridge.shutdown!
      end
      bridge.await_shutdown
      0
    end

    def self.configure_logging(level : ::Log::Severity, backend : ::Log::Backend, *, builder : ::Log::Builder = ::Log.builder) : Nil
      # The Matter library logs every request at info, several lines a minute
      library = level <= ::Log::Severity::Debug ? level : Math.max(level, ::Log::Severity::Warn)
      ::Log.setup(builder: builder) do |config|
        config.bind("*", level, backend)
        config.bind("matter.*", library, backend)
        # MQTT debug output can include authentication packet fields.
        config.bind("mqtt.*", Math.max(level, ::Log::Severity::Info), backend)
      end
    end

    # The heaters to bridge: every water heater on the account, or the ones
    # whose serial numbers are given
    def self.select_heaters(account : Account, serials : Array(String)?) : Array(Heater)
      heaters = account.heaters
      raise ArgumentError.new("The EcoNet account has no water heaters") if heaters.empty?
      return heaters unless serials

      missing = serials - heaters.map(&.serial_number)
      unless missing.empty?
        raise ArgumentError.new("ECONET_SERIAL_NUMBERS has #{missing.join(", ")}, which isn't a water heater on the account. " \
                                "The account has #{heaters.join(", ") { |heater| "#{heater.serial_number} (#{heater.name})" }}")
      end
      heaters.select { |heater| serials.includes?(heater.serial_number) }
    end

    # The power meter is for a bridge with one heater
    private def self.power_meter(meter : Proc(Float64?)?, heaters : Array(Heater)) : Tuple(Proc(Float64?)?, String?)
      return {nil, nil} unless meter
      return {meter, heaters.first.serial_number} if heaters.size == 1
      Log.warn { "ECONET_POWER_FILE is ignored, it's only used when the bridge has one heater" }
      {nil, nil}
    end

    def self.serial_numbers(text : String?) : Array(String)?
      return unless text
      serials = text.split(',').map(&.strip).reject(&.empty?).uniq!
      serials unless serials.empty?
    end

    private def self.connect_with_backoff(stop : Channel(Nil), &)
      delay = STARTUP_RETRY_DELAY
      until stop.closed?
        begin
          return yield
        rescue error : EcoNet::InvalidCredentialsError
          raise error
        rescue error : EcoNet::Error | IO::Error
          if error.is_a?(EcoNet::GenericHTTPError) && error.status_code == 429
            delay = Math.max(delay, RATE_LIMIT_RETRY_DELAY)
          end
          STDERR.puts "econet-matter: #{error.message}. Retrying in #{delay.total_seconds.to_i}s."
          select
          when stop.receive?
            break
          when timeout(delay)
            delay = Math.min(delay * 2, MAX_STARTUP_RETRY_DELAY)
          end
        end
      end
      nil
    end

    private def self.wait_for_network(stop : Channel(Nil)) : Array(Socket::IPAddress)?
      addresses = Matter::Network.local_ip_addresses_by_interface.values.flatten
      if addresses.empty?
        Log.warn { "Waiting for a usable LAN address before starting Matter" }
        while addresses.empty?
          select
          when stop.receive?
            return
          when timeout(NETWORK_RETRY_INTERVAL)
            addresses = Matter::Network.local_ip_addresses_by_interface.values.flatten
          end
        end
      end
      Matter::Network.select_local_ip_addresses(addresses)
    end

    private def self.required_env(key : String) : String
      value = ENV[key]?
      raise ArgumentError.new("#{key} is required") if value.nil? || value.empty?
      value
    end

    private def self.parse_port(text : String?) : Int32
      return Matter::Device::DEFAULT_PORT unless text
      port = text.to_i?
      raise ArgumentError.new("MATTER_PORT must be an integer between 0 and 65535") unless port && 0 <= port <= UInt16::MAX
      port
    end

    private def self.power_reader(path : String?) : Proc(Float64?)?
      return unless path
      -> : Float64? {
        info = File.info?(path)
        if info && info.file? && (Time.utc - info.modification_time) <= POWER_FILE_MAX_AGE
          File.read(path).strip.to_f64?
        end
      }
    end
  end

  # An account limited to the heaters chosen with ECONET_SERIAL_NUMBERS
  class FilteredAccount < Account
    getter heaters : Array(Heater)

    def initialize(@account : Account, @heaters : Array(Heater))
    end

    def refresh : Nil
      @account.refresh
    end

    def subscribe : Nil
      @account.subscribe
    end

    def close : Nil
      @account.close
    end
  end
end

require "digest/sha256"
require "econet"
require "goban"
require "matter"

module EcoNetMatter
  Log = ::Log.for("econet_matter")

  alias Mode = EcoNet::WaterHeater::Mode
  alias Status = Matter::InteractionModel::Status

  VERSION = {{ `shards version "#{__DIR__}"`.chomp.stringify }}

  # Matter's SoftwareVersion: 1.4.2 is 1_004_002, so every release increases it
  SOFTWARE_VERSION = VERSION.split('.').first(3).map(&.to_u32).reduce(0_u32) { |total, part| total * 1000 + part }
end

require "./econet_matter/heater"
require "./econet_matter/thermostat"
require "./econet_matter/energy"
require "./econet_matter/unit"
require "./econet_matter/bridge"

module EcoNetMatter
  # Where the bridge keeps its own records in the Matter storage file
  STORAGE_COLLECTION = Energy::COLLECTION
end

require "../../resource"

module Drar
  module CLI
    register_resource Resource.new("fulfillment-requests", "List, get, create, update, cancel, hide, unarchive, archive, upload or remove the account's fulfillment requests and quality check files")
  end
end

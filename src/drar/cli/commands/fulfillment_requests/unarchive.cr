require "../../command"
require "./records"

module Drar
  module CLI
    # Restores a cancelled fulfillment request the way the web app does.
    class FulfillmentRequestsUnarchive < Command
      getter resource : String = "fulfillment-requests"
      getter action : String = "unarchive"
      getter summary : String = "Unarchive a fulfillment request"
      getter arity : Arity = Arity::One
      getter usage_arguments : String = "<id>"

      # What a 404 from the restore endpoint can mean.
      NOT_FOUND_HINT = "hint: the API answers 404 when the fulfillment request is missing, belongs to " \
                       "another account or is not cancelled, or when the session lacks the " \
                       "manage:requests scope; check 'drarctl auth me' and run 'drarctl auth login' " \
                       "to sign in again"

      def examples : Array(String)
        [
          "drarctl fulfillment-requests unarchive 10",
        ]
      end

      def run(options : Options, output : IO) : Int32
        id = id_argument(options)
        json = explain_not_found(NOT_FOUND_HINT) { options.client.unarchive_fulfillment_request(id) }
        FulfillmentRequestRecords.single(options.client, options.formatter, output, json)

        EXIT_SUCCESS
      end
    end

    register FulfillmentRequestsUnarchive.new
  end
end

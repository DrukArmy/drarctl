require "../../command"

module Drar
  module CLI
    # Hides one of the account's fulfillment requests and its reports.
    #
    # Hiding removes the printed weight from the account's statistics and can
    # only be undone by support, so the warning and confirmation match the web
    # app before the request is sent.
    class FulfillmentRequestsHide < Command
      getter resource : String = "fulfillment-requests"
      getter action : String = "hide"
      getter summary : String = "Hide a fulfillment request and its reports"
      getter arity : Arity = Arity::One
      getter usage_arguments : String = "<id>"

      CONFIRMATION_PHRASE = "CONFIRM"

      WARNING = [
        "WARNING! HIDING AFFECTS YOUR STATISTICS",
        "If you hide a task, all your kilograms and everything you printed for the army disappear from your profile: hidden reports are not counted in the statistics.",
        "Clicked by accident? Contact support and we will restore all your data.",
      ]

      # What a 404 from the hide endpoint can mean.
      NOT_FOUND_HINT = "hint: the API answers 404 Not Found when the fulfillment request is missing or belongs to " \
                       "another account, or when the session lacks the manage:requests scope; " \
                       "check 'drarctl auth me' and run 'drarctl auth login' to sign in again"

      def examples : Array(String)
        [
          "drarctl fulfillment-requests hide 10",
          "drarctl fulfillment-requests hide 10 --yes",
        ]
      end

      def setup(parser : OptionParser, flags : Flags) : Nil
        flags.on parser, "--yes", "Skip the confirmation prompt (for scripted runs)"
      end

      def run(options : Options, output : IO) : Int32
        id = id_argument(options)
        warn_before_hide(options.error)
        confirm_or_abort(options)
        explain_not_found(NOT_FOUND_HINT) { options.client.hide_fulfillment_request(id) }
        options.formatter.single output, Record{"id" => id, "hidden" => "true"}

        EXIT_SUCCESS
      end

      private def warn_before_hide(error : IO) : Nil
        WARNING.each { |line| error.puts line }
        error.flush
      end

      # Requires the same phrase as the web app, unless `--yes` was passed.
      private def confirm_or_abort(options : Options) : Nil
        return if options.flags.set?("yes")

        error = options.error
        error.print "Type \"#{CONFIRMATION_PHRASE}\" to confirm: "
        error.flush
        return if options.input.gets == CONFIRMATION_PHRASE

        raise Drar::Error.new("aborted: the fulfillment request was not hidden; " \
                              "type \"#{CONFIRMATION_PHRASE}\" at the prompt or pass --yes")
      end
    end

    register FulfillmentRequestsHide.new
  end
end

require "../../command"

module Drar
  module CLI
    # Deletes one of the account's fulfillment reports.
    #
    # This removes the whole report, unlike `remove <attachment-id>`, which
    # deletes only an uploaded report image. The API deletes a report only while
    # its quality is unknown and it has not arrived or been received.
    class FulfillmentReportsDelete < Command
      getter resource : String = "fulfillment-reports"
      getter action : String = "delete"
      getter summary : String = "Delete a fulfillment report"
      getter arity : Arity = Arity::One
      getter usage_arguments : String = "<id>"

      # What a 404 from the delete endpoint can mean.
      NOT_FOUND_HINT = "hint: the API answers 404 when the fulfillment report is missing or belongs to " \
                       "another account, or when the session lacks the manage:requests scope; " \
                       "check 'drarctl auth me' and run 'drarctl auth login' to sign in again"

      FORBIDDEN_HINT = "hint: the API answers 403 when the session's role is not allowed to delete " \
                       "fulfillment reports; check 'drarctl auth me' and sign in with an account that can delete them"

      UNPROCESSABLE_HINT = "hint: the API deletes only a fulfillment report with unknown quality and a " \
                           "tracking status other than arrived or received"

      def examples : Array(String)
        [
          "drarctl fulfillment-reports delete 20",
          "drarctl fulfillment-reports delete 20 --yes",
        ]
      end

      def setup(parser : OptionParser, flags : Flags) : Nil
        flags.on parser, "--yes", "Skip the confirmation prompt (for scripted runs)"
      end

      def run(options : Options, output : IO) : Int32
        id = id_argument(options)
        confirm_or_abort(options, id)
        delete_report(options, id)
        options.formatter.single output, Record{"id" => id}

        EXIT_SUCCESS
      end

      # Asks for a plain yes/no confirmation, unless `--yes` was passed.
      private def confirm_or_abort(options : Options, id : String) : Nil
        return if options.flags.set?("yes")

        error = options.error
        error.print "Delete fulfillment report #{id}? [y/N]: "
        error.flush
        answer = options.input.gets
        return if answer && %w[y yes].includes?(answer.strip.downcase)

        raise Drar::Error.new("aborted: the fulfillment report was not deleted; " \
                              "pass --yes to skip the prompt")
      end

      private def delete_report(options : Options, id : String) : Nil
        options.client.delete_fulfillment_report(id)
      rescue ex : ClientError
        hint = deletion_hint(ex)
        raise ex unless hint

        raise ClientError.new(
          ex.message,
          cause: ex,
          response: ex.response,
          field_errors: ex.field_errors,
          hint: hint,
        )
      end

      private def deletion_hint(ex : ClientError) : String?
        case ex.response.try(&.status_code)
        when 404 then NOT_FOUND_HINT
        when 403 then FORBIDDEN_HINT
        when 422 then UNPROCESSABLE_HINT
        end
      end
    end

    register FulfillmentReportsDelete.new
  end
end

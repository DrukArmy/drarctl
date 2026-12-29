require "signal"

require "../../command"
require "../../formatters/text"
require "./records"

module Drar
  module CLI
    # Ctrl-C while answering the report image prompts.
    class Interrupt < Exception
    end

    # Shared flag so a trapped SIGINT or an interrupt from the prompt IO is
    # visible across the prompt helpers.
    class InterruptFlag
      @interrupted = Atomic(Bool).new(false)

      def set : Nil
        @interrupted.set(true)
      end

      def set? : Bool
        @interrupted.get
      end
    end

    # Creates a fulfillment report for a fulfillment request.
    class FulfillmentReportsCreate < Command
      getter resource : String = "fulfillment-reports"
      getter action : String = "create"
      getter summary : String = "Create a fulfillment report"

      QUANTITY_MAX       = 100000
      COMMENT_MAX        =   2000
      IMAGE_COUNT        =      2
      IMAGE_MAX_ATTEMPTS =      3

      # What a 404 from the create endpoint can mean: the API hides a
      # fulfillment request that is not available to the account and a token
      # without the write scope.
      NOT_FOUND_HINT = "hint: the API answers 404 when the fulfillment request is missing or not available to " \
                       "this account, or when the session lacks the manage:requests scope; " \
                       "run 'drarctl auth login' to sign in again"

      def examples : Array(String)
        [
          "drarctl fulfillment-reports create --fulfillment-request-id=10 --quantity=5",
          %(drarctl fulfillment-reports create --fulfillment-request-id=10 --quantity=5 --comment="Looks good"),
          "drarctl fulfillment-reports create --fulfillment-request-id=10 --quantity=5 --image=one.jpg --image=two.jpg",
        ]
      end

      def setup(parser : OptionParser, flags : Flags) : Nil
        flags.on parser, "--fulfillment-request-id=ID", "Fulfillment request id (required)"
        flags.on parser, "--quantity=N", "Quantity sent, 1 to #{QUANTITY_MAX} (required)"
        flags.on parser, "--comment=TEXT", "Comment (max #{COMMENT_MAX} characters)"
        flags.on_many parser, "--image=PATH", "Report image to upload (repeatable, up to #{IMAGE_COUNT}; smaller than 100 MB)"
        flags.on parser, "--no-prompt", "Do not ask for report images (for scripted runs)"
      end

      def field_flag(field : String) : String?
        case field
        when "fulfillment_request_id"      then "fulfillment-request-id"
        when "quantity_sent"               then "quantity"
        when "fulfillment_request_comment" then "comment"
        end
      end

      def run(options : Options, output : IO) : Int32
        fields = create_fields(options)
        paths = image_paths(options)
        json = explain_not_found(NOT_FOUND_HINT) { options.client.create_fulfillment_report(fields) }
        id = Fields.text_field(Fields.unwrap(json), "id") ||
             raise Drar::Error.new("the API created the report without an id")

        uploaded = [] of JSON::Any
        failures = 0
        begin
          if !paths.empty?
            uploaded, failures = upload_paths(options, id, paths)
          elsif prompt?(options, output)
            uploaded, failures = prompt_and_upload(options, id)
          end
        rescue ex : Drar::UnauthorizedError
          # The report exists even when the upload needs a fresh sign-in, so
          # keep its id on stdout before the CLI's credential handler runs.
          print_report(options, output, json, id)
          options.error.puts "drarctl: report #{id} was created; sign in again to upload images " \
                             "with 'drarctl fulfillment-reports upload #{id} --file=PATH'"
          raise ex
        end

        add_images(json, uploaded)
        print_report(options, output, json, id)

        failures.zero? ? EXIT_SUCCESS : EXIT_FAILURE
      end

      private def print_report(options : Options, output : IO, json : JSON::Any, id : String) : Nil
        FulfillmentReportRecords.single(options.client, options.formatter, output, json)
      rescue Drar::Error
        options.formatter.single output, Record{"id" => id}
      end

      private def create_fields(options : Options) : Hash(String, String | Int32 | Int64)
        fields = {} of String => String | Int32 | Int64
        add_required(fields, options)
        add_optional(fields, options)
        fields
      end

      private def add_required(fields : Hash(String, String | Int32 | Int64), options : Options) : Nil
        missing = [] of String
        missing << "--fulfillment-request-id" unless options.flags.set?("fulfillment-request-id")
        missing << "--quantity" unless options.flags.set?("quantity")
        raise UsageError.new("#{resource} #{action} needs #{missing.join(", ")}") unless missing.empty?

        request = flag_value(options, "fulfillment-request-id")
        fields["fulfillment_request_id"] = positive(request, "fulfillment-request-id")
        fields["quantity_sent"] = quantity(flag_value(options, "quantity"))
      end

      private def add_optional(fields : Hash(String, String | Int32 | Int64), options : Options) : Nil
        if options.flags.set?("comment")
          comment = flag_value(options, "comment")
          if comment.size > COMMENT_MAX
            raise UsageError.new("--comment is too long (maximum #{COMMENT_MAX} characters)")
          end
          fields["fulfillment_request_comment"] = comment
        end
      end

      private def flag_value(options : Options, name : String) : String
        text = options.flags[name].to_s
        raise UsageError.new("--#{name} needs a value") if text.empty?

        text
      end

      private def positive(text : String, name : String) : Int64
        number = text.to_i64?
        raise UsageError.new("--#{name} needs a positive number") unless number && number > 0

        number
      end

      private def quantity(text : String) : Int32
        number = text.to_i64?
        raise UsageError.new("--quantity needs a positive number") unless number && number > 0

        if number > QUANTITY_MAX
          raise UsageError.new("--quantity must be at most #{QUANTITY_MAX}")
        end

        number.to_i32
      end

      private def image_paths(options : Options) : Array(String)
        paths = options.flags.many("image")
        raise UsageError.new("--image may be passed at most #{IMAGE_COUNT} times") if paths.size > IMAGE_COUNT

        paths.each do |path|
          raise UsageError.new("--image needs a value") if path.empty?
          validate_image(path)
        end
        paths
      end

      private def validate_image(path : String) : Nil
        Client.validate_attachment_file(path, images_only: true)
      rescue ex : Drar::Error
        raise UsageError.new(ex.message)
      end

      # Only a terminal running text output can answer the prompts.
      private def prompt?(options : Options, output : IO) : Bool
        return false if options.flags.set?("no-prompt")
        return false unless options.formatter.is_a?(TextFormatter)

        options.input.tty? && output.tty?
      end

      private def upload_paths(options : Options, id : String, paths : Array(String)) : {Array(JSON::Any), Int32}
        uploaded = [] of JSON::Any
        failures = 0

        paths.each_with_index do |path, index|
          attachment = upload_one(options, id, path, index + 1)
          if attachment
            uploaded << attachment
          else
            failures += 1
          end
        end

        {uploaded, failures}
      end

      private def prompt_and_upload(options : Options, id : String) : {Array(JSON::Any), Int32}
        paths = [] of String
        interrupted = InterruptFlag.new

        with_interrupt_trap(interrupted) do
          (1..IMAGE_COUNT).each do |number|
            path = choose_image_path(options, id, number, interrupted)
            # EOF or Ctrl-C stops the whole image flow: nothing is uploaded,
            # and the notice tells the user how to attach the images later.
            return {[] of JSON::Any, 0} unless path

            paths << path unless path.empty?
          end
        end

        upload_paths(options, id, paths)
      end

      private def with_interrupt_trap(interrupted : InterruptFlag, &) : Nil
        {% if flag?(:unix) %}
          previous = Signal::INT.trap_handler?
          Signal::INT.trap { |_signal| interrupted.set }
          begin
            yield
          ensure
            if handler = previous
              Signal::INT.trap { |signal| handler.call(signal) }
            else
              Signal::INT.reset
            end
          end
        {% else %}
          yield
        {% end %}
      end

      # Returns a validated path, `""` for a skipped slot, or `nil` when the
      # prompts should stop because of EOF or Ctrl-C.
      private def choose_image_path(
        options : Options,
        id : String,
        number : Int32,
        interrupted : InterruptFlag,
      ) : String?
        error = options.error
        attempts = 0

        loop do
          error.print "Image #{number} of #{IMAGE_COUNT} path (blank to skip): "
          error.flush

          answer = read_answer(options, interrupted)
          if interrupted.set?
            upload_later_notice(error, id, "Interrupted; report #{id} was created")
            return
          end
          unless answer
            upload_later_notice(error, id, "No more input; report #{id} was created")
            return
          end

          path = answer.strip
          return "" if path.empty?

          begin
            Client.validate_attachment_file(path, images_only: true)
            return path
          rescue ex : Drar::Error
            attempts += 1
            exhausted = attempts >= IMAGE_MAX_ATTEMPTS
            hint = exhausted ? "" : " (try again or leave blank to skip)"
            error.puts "drarctl: #{ex.message}#{hint}"
            if exhausted
              upload_later_notice(error, id, "Skipped image #{number} for report #{id}")
              return ""
            end
          end
        end
      end

      private def read_answer(options : Options, interrupted : InterruptFlag) : String?
        return if interrupted.set?

        input = options.input
        {% if flag?(:unix) %}
          return read_tty_line(input, interrupted) if input.is_a?(IO::FileDescriptor) && input.tty?
        {% end %}

        input.gets
      rescue Interrupt
        interrupted.set
        nil
      end

      {% if flag?(:unix) %}
        # Reads one line from a terminal without a blocking syscall, so a
        # trapped SIGINT can stop a prompt that is waiting for input.
        private def read_tty_line(input : IO::FileDescriptor, interrupted : InterruptFlag) : String?
          fd = input.fd
          flags = LibC.fcntl(fd, LibC::F_GETFL)
          return input.gets if flags == -1

          LibC.fcntl(fd, LibC::F_SETFL, flags | LibC::O_NONBLOCK)
          line = [] of UInt8
          eof = false

          begin
            loop do
              return if interrupted.set?

              byte = uninitialized UInt8
              count = LibC.read(fd, pointerof(byte), 1)
              if count > 0
                break if byte == '\n'.ord
                line << byte
              elsif count == 0
                eof = true
                break
              elsif Errno.value != Errno::EAGAIN && Errno.value != Errno::EINTR
                raise IO::Error.from_errno("Error reading terminal input")
              else
                sleep 0.05.seconds
              end
            end
          ensure
            LibC.fcntl(fd, LibC::F_SETFL, flags)
          end

          return if interrupted.set? || (eof && line.empty?)
          return "" if line.empty?

          String.new(line.to_unsafe, line.size)
        end
      {% end %}

      private def upload_later_notice(error : IO, id : String, prefix : String) : Nil
        error.puts "#{prefix}; upload images with 'drarctl fulfillment-reports upload #{id} --file=PATH'"
      end

      private def upload_one(options : Options, id : String, path : String, number : Int32) : JSON::Any?
        attachment = options.client.attach_fulfillment_report_image(id, path)
        data = Fields.unwrap(attachment)
        options.error.puts "Uploaded image #{number} for report #{id}: " \
                           "id=#{Fields.text_field(data, "id")} " \
                           "filename=#{Fields.text_field(data, "filename")} " \
                           "url=#{Fields.text_field(data, "url")}"
        attachment
      rescue ex : Drar::UnauthorizedError
        raise ex
      rescue ex : Drar::Error
        options.error.puts "Image #{number} upload failed for report #{id}: #{ex.message}; " \
                           "retry with 'drarctl fulfillment-reports upload #{id} --file=PATH'"
        nil
      end

      private def add_images(json : JSON::Any, uploaded : Array(JSON::Any)) : Nil
        return if uploaded.empty?

        hash = Fields.unwrap(json).as_h?
        return unless hash

        images = hash["images"]?.try(&.as_a?) || [] of JSON::Any
        uploaded.each { |attachment| images << Fields.unwrap(attachment) }
        hash["images"] = JSON::Any.new(images)
      end
    end

    register FulfillmentReportsCreate.new
  end
end

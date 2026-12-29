require "file_utils"
require "http/status"
require "json"
require "minitest/autorun"
require "random/secure"

require "../../cli"
require "../test_helper"

# :nodoc:
alias CreateImagesInterrupt = Drar::CLI::Interrupt

# :nodoc:
class CreateImagesFakeTTY < IO::Memory
  def initialize(answers : String = "")
    super()
    print answers
    rewind
  end

  def tty? : Bool
    true
  end
end

# :nodoc:
class CreateImagesInterruptTTY < CreateImagesFakeTTY
  def gets(delimiter : Char = '\n', chomp : Bool = false) : String?
    line = super
    raise CreateImagesInterrupt.new unless line

    line
  end
end

# :nodoc:
class CLICommandsFulfillmentReportsCreateImagesTest < Minitest::Test
  include Drar::CLI::TestHelper

  alias MultipartPart = NamedTuple(headers: Hash(String, String), body: String)

  private def create_args : Array(String)
    ["fulfillment-reports", "create", "--fulfillment-request-id=10", "--quantity=5"]
  end

  private def no_env : Hash(String, String)
    Hash(String, String).new
  end

  # The value of the first top-level `key  value` line, or nil when absent.
  private def flat_field(output : String, key : String) : String?
    line = output.lines.find { |candidate| candidate == key || candidate.starts_with?("#{key} ") }
    return unless line

    line[key.size..].strip
  end

  private def attachment_calls(server : Drar::Fake::Server) : Array(Drar::Fake::Call)
    server.calls.select { |call| call.method == "POST" && call.path == "/api/attachments" }
  end

  private def with_temp_file(name : String, content : String = "image-bytes", &)
    directory = File.join(Dir.tempdir, "drarctl-cli-create-images-#{Process.pid}-#{Random::Secure.hex(8)}")
    Dir.mkdir_p(directory)
    path = File.join(directory, name)
    File.write(path, content)

    begin
      yield path
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  private def with_sparse_file(name : String, size : UInt64, &)
    directory = File.join(Dir.tempdir, "drarctl-cli-create-images-#{Process.pid}-#{Random::Secure.hex(8)}")
    Dir.mkdir_p(directory)
    path = File.join(directory, name)
    File.open(path, "w", &.truncate(size))

    begin
      yield path
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  private def with_temp_directory(&)
    directory = File.join(Dir.tempdir, "drarctl-cli-create-images-dir-#{Process.pid}-#{Random::Secure.hex(8)}")
    Dir.mkdir_p(directory)

    begin
      yield directory
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  private def multipart_parts(body : String, content_type : String) : Array(MultipartPart)
    match = content_type.match(/boundary=([^;]+)/)
    raise "no multipart boundary in #{content_type.inspect}" unless match

    boundary = match[1].strip('"')
    delimiter = "--#{boundary}"
    parts = [] of MultipartPart

    body.split(delimiter).each do |chunk|
      next if chunk.empty?
      next if chunk.starts_with?("--")

      chunk = chunk.sub(/\A\r\n/, "")
      split_at = chunk.index("\r\n\r\n")
      next unless split_at

      headers_text = chunk[0, split_at]
      content = chunk[(split_at + 4)..].chomp("\r\n")
      headers = {} of String => String
      headers_text.split("\r\n").each do |line|
        name, colon, value = line.partition(':')
        next unless colon == ":"
        headers[name.strip.downcase] = value.strip
      end
      parts << {headers: headers, body: content}
    end

    parts
  end

  private def multipart_fields(parts : Array(MultipartPart)) : Hash(String, String)
    fields = {} of String => String
    parts.each do |part|
      disposition = part[:headers]["content-disposition"]?
      next unless disposition
      next if disposition.includes?(%(name="file"))

      if match = disposition.match(/name="([^"]+)"/)
        fields[match[1]] = part[:body]
      end
    end

    fields
  end

  private def multipart_file_part(parts : Array(MultipartPart)) : MultipartPart
    part = parts.find do |candidate|
      disposition = candidate[:headers]["content-disposition"]?
      disposition && disposition.includes?(%(name="file"))
    end
    assert part, "missing multipart file part"
    part.not_nil!
  end

  # Asserts one `POST /api/attachments` call carried the fields and file of one
  # fulfillment report image.
  private def assert_image_call(call : Drar::Fake::Call, filename : String, media_type : String, content : String)
    assert_equal "POST", call.method
    assert_equal "/api/attachments", call.path

    content_type = call.headers["Content-Type"]?
    refute_nil content_type
    assert content_type.not_nil!.starts_with?("multipart/form-data; boundary=")

    parts = multipart_parts(call.body.not_nil!, content_type.not_nil!)
    fields = multipart_fields(parts)
    assert_equal "FulfillmentReport", fields["record_type"]
    assert_equal "21", fields["record_id"]
    assert_equal "images", fields["name"]

    file = multipart_file_part(parts)
    assert_includes file[:headers]["content-disposition"].not_nil!, %(filename="#{filename}")
    assert_equal media_type, file[:headers]["content-type"]
    assert_equal content, file[:body]
  end

  private def cache_control(value : String) : HTTP::Headers
    headers = HTTP::Headers.new
    headers["Cache-Control"] = value
    headers
  end

  # Runs *args* with a TTY input pre-filled with *answers* and a separate
  # writable TTY output. With *interrupt*, the input raises an interrupt once
  # *answers* are exhausted.
  private def run_with_tty(
    args : Array(String),
    env : Hash(String, String),
    answers : String,
    interrupt : Bool = false,
  ) : {Int32, String, String}
    input = interrupt ? CreateImagesInterruptTTY.new(answers) : CreateImagesFakeTTY.new(answers)
    output = CreateImagesFakeTTY.new
    run_cli(args, env, input: input, output: output)
  end

  def test_create_help_lists_image_flags_and_an_example
    code, output, error = run_cli(create_args + ["--help"], no_env)

    assert_equal 0, code
    assert_empty error
    assert_includes output, "--image=PATH"
    assert_includes output, "--no-prompt"
    examples = output.lines.select { |line| line.starts_with?("  $ drarctl fulfillment-reports create ") }
    assert examples.any?(&.includes?("--image")), "expected an example with --image:\n#{output}"
  end

  def test_create_interactively_uploads_two_valid_images
    with_server do |server|
      with_temp_file("first.png", "first-bytes") do |first|
        with_temp_file("second.jpg", "second-bytes") do |second|
          code, output, error = run_with_tty(create_args, api_env(server), "#{first}\n#{second}\n")

          assert_equal 0, code
          assert_equal "21", flat_field(output, "id")
          assert_includes output, "images"
          assert_includes output, "first.png"
          assert_includes output, "second.jpg"

          assert_equal(
            "Image 1 of 2 path (blank to skip): " \
            "Image 2 of 2 path (blank to skip): " \
            "Uploaded image 1 for report 21: id=1 filename=first.png url=#{server.attachment_records[0]["url"].as_s}\n" \
            "Uploaded image 2 for report 21: id=2 filename=second.jpg url=#{server.attachment_records[1]["url"].as_s}\n",
            error,
          )

          calls = attachment_calls(server)
          assert_equal 2, calls.size
          assert_image_call calls[0], "first.png", "image/png", "first-bytes"
          assert_image_call calls[1], "second.jpg", "image/jpeg", "second-bytes"

          images = server.fulfillment_report_records.last["images"].as_a
          assert_equal 2, images.size
          assert_equal 1, images[0]["id"].as_i
          assert_equal "first.png", images[0]["filename"].as_s
          assert_equal 2, images[1]["id"].as_i
          assert_equal "second.jpg", images[1]["filename"].as_s
        end
      end
    end
  end

  def test_create_interactively_skips_blank_slots
    with_server do |server|
      code, output, error = run_with_tty(create_args, api_env(server), "\n\n")

      assert_equal 0, code
      assert_equal "21", flat_field(output, "id")
      assert_equal "Image 1 of 2 path (blank to skip): Image 2 of 2 path (blank to skip): ", error
      assert_empty attachment_calls(server)
    end
  end

  def test_create_interactively_accepts_a_second_image_after_blank_first
    with_server do |server|
      with_temp_file("second.jpg", "second-bytes") do |second|
        code, output, error = run_with_tty(create_args, api_env(server), "\n#{second}\n")

        assert_equal 0, code
        assert_equal "21", flat_field(output, "id")
        assert_includes error, "Image 1 of 2 path (blank to skip): "
        assert_includes error, "Image 2 of 2 path (blank to skip): "
        assert_includes error, "for report 21: id=1 filename=second.jpg url=#{server.attachment_records[0]["url"].as_s}\n"

        calls = attachment_calls(server)
        assert_equal 1, calls.size
        assert_image_call calls[0], "second.jpg", "image/jpeg", "second-bytes"
      end
    end
  end

  def test_create_interactively_handles_immediate_eof
    with_server do |server|
      code, output, error = run_with_tty(create_args, api_env(server), "")

      assert_equal 0, code
      assert_equal "21", flat_field(output, "id")
      assert_includes error, "Image 1 of 2 path (blank to skip): "
      refute_includes error, "Image 2 of 2 path (blank to skip): "
      assert_includes error, "drarctl fulfillment-reports upload 21 --file=PATH"
      assert_empty attachment_calls(server)
    end
  end

  def test_create_interactively_handles_interrupt_on_the_second_prompt
    with_server do |server|
      code, output, error = run_with_tty(create_args, api_env(server), "\n", interrupt: true)

      assert_equal 0, code
      assert_equal "21", flat_field(output, "id")
      assert_includes error, "Image 1 of 2 path (blank to skip): "
      assert_includes error, "Image 2 of 2 path (blank to skip): "
      assert_includes error, "drarctl fulfillment-reports upload 21 --file=PATH"
      refute_includes error, "drarctl: Exception"
      refute_includes error, "255"
    end
  end

  def test_create_interactively_stops_on_eof_after_a_valid_first_answer
    with_server do |server|
      with_temp_file("first.png", "first-bytes") do |first|
        code, output, error = run_with_tty(create_args, api_env(server), "#{first}\n")

        assert_equal 0, code
        assert_equal "21", flat_field(output, "id")
        assert_includes error, "Image 1 of 2 path (blank to skip): "
        assert_includes error, "Image 2 of 2 path (blank to skip): "
        assert_includes error, "drarctl fulfillment-reports upload 21 --file=PATH"
        refute_includes error, "Uploaded image "
        assert_empty attachment_calls(server)
      end
    end
  end

  def test_create_interactively_stops_on_interrupt_after_a_valid_first_answer
    with_server do |server|
      with_temp_file("first.png", "first-bytes") do |first|
        code, output, error = run_with_tty(create_args, api_env(server), "#{first}\n", interrupt: true)

        assert_equal 0, code
        assert_equal "21", flat_field(output, "id")
        assert_includes error, "Image 1 of 2 path (blank to skip): "
        assert_includes error, "Image 2 of 2 path (blank to skip): "
        assert_includes error, "drarctl fulfillment-reports upload 21 --file=PATH"
        refute_includes error, "Uploaded image "
        assert_empty attachment_calls(server)
      end
    end
  end

  def test_create_interactively_reprompts_after_each_invalid_path
    bad = File.join(Dir.tempdir, "drarctl-create-images-missing-#{Process.pid}-#{Random::Secure.hex(8)}.jpg")
    with_temp_directory do |directory|
      with_temp_file("empty.jpg", "") do |empty|
        with_temp_file("note.txt", "image-bytes") do |text|
          with_sparse_file("huge.jpg", 100_u64 * 1024_u64 * 1024_u64) do |huge|
            with_temp_file("first.jpg", "first-bytes") do |valid|
              {
                bad                                => /readable file/i,
                File.join(directory, "folder.jpg") => /readable file/i,
                empty                              => /empty/i,
                text                               => /unsupported file type/i,
                huge                               => /100 MB/,
              }.each do |invalid, message|
                with_server do |server|
                  code, output, error = run_with_tty(create_args, api_env(server), "#{invalid}\n#{valid}\n\n")

                  assert_equal 0, code, invalid
                  assert_equal "21", flat_field(output, "id"), invalid
                  assert_match message, error, invalid
                  assert_includes error, "drarctl: ", invalid
                  assert_includes error, "(try again or leave blank to skip)\n", invalid
                  assert_equal 2, error.scan("Image 1 of 2 path (blank to skip): ").size, invalid
                  assert_includes error, "Image 2 of 2 path (blank to skip): ", invalid
                  assert_includes error, "filename=first.jpg", invalid

                  calls = attachment_calls(server)
                  assert_equal 1, calls.size, invalid
                  assert_image_call calls[0], "first.jpg", "image/jpeg", "first-bytes"
                end
              end
            end
          end
        end
      end
    end
  end

  def test_create_interactively_skips_a_slot_after_three_invalid_answers
    missing = File.join(Dir.tempdir, "drarctl-create-images-missing-#{Process.pid}-#{Random::Secure.hex(8)}.jpg")
    with_temp_file("empty.jpg", "") do |empty|
      with_temp_file("note.txt", "image-bytes") do |text|
        with_temp_file("second.png", "second-bytes") do |second|
          with_server do |server|
            code, output, error = run_with_tty(create_args, api_env(server), "#{missing}\n#{empty}\n#{text}\n\n")

            assert_equal 0, code
            assert_equal "21", flat_field(output, "id")
            assert_equal 3, error.scan("Image 1 of 2 path (blank to skip): ").size
            assert_includes error, "Image 2 of 2 path (blank to skip): "
            assert_includes error, "(try again or leave blank to skip)\n"
            assert_includes error, "drarctl fulfillment-reports upload 21 --file=PATH"
            assert_empty attachment_calls(server)
          end

          with_server do |server|
            code, output, error = run_with_tty(create_args, api_env(server), "#{missing}\n#{empty}\n#{text}\n#{second}\n")

            assert_equal 0, code
            assert_equal "21", flat_field(output, "id")
            assert_includes error, "drarctl fulfillment-reports upload 21 --file=PATH"
            assert_includes error, "filename=second.png"

            calls = attachment_calls(server)
            assert_equal 1, calls.size
            assert_image_call calls[0], "second.png", "image/png", "second-bytes"
          end
        end
      end
    end
  end

  def test_create_interactively_reports_upload_failure_and_continues
    with_server do |server|
      server.path_failures["/api/attachments"] = {
        HTTP::Status::UNPROCESSABLE_ENTITY,
        %({"success":false,"error":{"fields":{"images":[{"code":"content_type_invalid","message":"is not an accepted file type"}]}}}),
      }

      with_temp_file("first.png", "first-bytes") do |first|
        with_temp_file("second.jpg", "second-bytes") do |second|
          code, output, error = run_with_tty(create_args, api_env(server), "#{first}\n#{second}\n")

          assert_equal 1, code
          assert_equal "21", flat_field(output, "id")
          assert_includes error, "Image 1 upload failed for report 21: "
          assert_includes error, "is not an accepted file type"
          assert_includes error, "Image 2 upload failed for report 21: "
          assert_includes error, "retry with 'drarctl fulfillment-reports upload 21 --file=PATH'\n"
          refute_includes error, "Uploaded image "
          assert_equal 2, attachment_calls(server).size
        end
      end
    end
  end

  def test_create_interactively_reports_a_server_error_upload_failure
    with_server do |server|
      server.path_failures["/api/attachments"] = {HTTP::Status::INTERNAL_SERVER_ERROR, "boom"}

      with_temp_file("first.png", "first-bytes") do |first|
        code, output, error = run_with_tty(create_args, api_env(server), "#{first}\n\n")

        assert_equal 1, code
        assert_equal "21", flat_field(output, "id")
        assert_includes error, "Image 1 upload failed for report 21: "
        assert_includes error, "the API failed to serve the request"
        assert_includes error, "retry with 'drarctl fulfillment-reports upload 21 --file=PATH'\n"
        assert_equal 1, attachment_calls(server).size
      end
    end
  end

  def test_create_without_a_tty_does_not_prompt_or_upload
    with_server do |server|
      code, output, error = run_cli(create_args, api_env(server))

      assert_equal 0, code
      assert_equal "21", flat_field(output, "id")
      assert_empty error
      assert_empty attachment_calls(server)
    end
  end

  def test_create_with_no_prompt_does_not_prompt_on_a_tty
    with_server do |server|
      code, output, error = run_with_tty(create_args + ["--no-prompt"], api_env(server), "first.png\nsecond.jpg\n")

      assert_equal 0, code
      assert_equal "21", flat_field(output, "id")
      assert_empty error
      assert_empty attachment_calls(server)
    end
  end

  def test_create_in_json_on_a_tty_does_not_prompt
    with_server do |server|
      code, output, error = run_with_tty(create_args + ["--format=json"], api_env(server), "first.png\nsecond.jpg\n")

      assert_equal 0, code
      assert_empty error
      parsed = JSON.parse(output)
      assert_equal "21", parsed["id"].as_s
      assert_empty parsed["images"].as_a
      assert_empty attachment_calls(server)
    end
  end

  def test_create_in_markdown_on_a_tty_does_not_prompt
    with_server do |server|
      code, output, error = run_with_tty(create_args + ["--format=markdown"], api_env(server), "first.png\nsecond.jpg\n")

      assert_equal 0, code
      assert_empty error
      assert_equal 3, output.chomp.split("\n").size
      assert_includes output.lines[2], "21"
      assert_empty attachment_calls(server)
    end
  end

  def test_create_with_image_flags_does_not_prompt_on_a_tty
    with_server do |server|
      with_temp_file("first.png", "first-bytes") do |first|
        code, output, error = run_with_tty(create_args + ["--image=#{first}"], api_env(server), "second.jpg\n")

        assert_equal 0, code
        assert_equal "21", flat_field(output, "id")
        assert_equal(
          "Uploaded image 1 for report 21: id=1 filename=first.png url=#{server.attachment_records[0]["url"].as_s}\n",
          error,
        )
        refute_includes error, "path (blank to skip)"

        calls = attachment_calls(server)
        assert_equal 1, calls.size
        assert_image_call calls[0], "first.png", "image/png", "first-bytes"
      end
    end
  end

  def test_create_uploads_two_images_from_flags_in_json
    with_server do |server|
      with_temp_file("first.png", "first-bytes") do |first|
        with_temp_file("second.jpg", "second-bytes") do |second|
          code, output, error = run_cli(
            create_args + ["--image=#{first}", "--image=#{second}", "--format=json"],
            api_env(server),
          )

          assert_equal 0, code
          refute_includes error, "path (blank to skip)"
          assert_equal(
            "Uploaded image 1 for report 21: id=1 filename=first.png url=#{server.attachment_records[0]["url"].as_s}\n" \
            "Uploaded image 2 for report 21: id=2 filename=second.jpg url=#{server.attachment_records[1]["url"].as_s}\n",
            error,
          )

          parsed = JSON.parse(output)
          assert_equal "21", parsed["id"].as_s
          images = parsed["images"].as_a
          assert_equal 2, images.size
          first_image = JSON.parse(images[0].as_s)
          assert_equal 1, first_image["id"].as_i
          assert_equal "first.png", first_image["filename"].as_s
          assert_equal server.attachment_records[0]["url"].as_s, first_image["url"].as_s
          second_image = JSON.parse(images[1].as_s)
          assert_equal 2, second_image["id"].as_i
          assert_equal "second.jpg", second_image["filename"].as_s
          assert_equal server.attachment_records[1]["url"].as_s, second_image["url"].as_s

          calls = attachment_calls(server)
          assert_equal 2, calls.size
          assert_image_call calls[0], "first.png", "image/png", "first-bytes"
          assert_image_call calls[1], "second.jpg", "image/jpeg", "second-bytes"
        end
      end
    end
  end

  def test_create_with_image_reports_an_upload_failure
    with_server do |server|
      server.path_failures["/api/attachments"] = {HTTP::Status::INTERNAL_SERVER_ERROR, "boom"}

      with_temp_file("first.png", "first-bytes") do |first|
        code, output, error = run_cli(create_args + ["--image=#{first}"], api_env(server))

        assert_equal 1, code
        assert_equal "21", flat_field(output, "id")
        assert_includes error, "Image 1 upload failed for report 21: "
        assert_includes error, "the API failed to serve the request"
        assert_includes error, "retry with 'drarctl fulfillment-reports upload 21 --file=PATH'\n"
        assert_equal 1, attachment_calls(server).size
      end
    end
  end

  def test_create_with_image_upload_unauthorized_prints_report_and_exits_four
    with_server do |server|
      server.path_failures["/api/attachments"] = {
        HTTP::Status::UNAUTHORIZED,
        %({"success":false,"error":{"code":"unauthorized","message":"Unauthorized"}}),
      }

      with_temp_file("first.png", "first-bytes") do |first|
        code, output, error = run_cli(create_args + ["--image=#{first}"], api_env(server))

        assert_equal 4, code
        assert_equal "21", flat_field(output, "id")
        assert_includes error, "report 21"
        assert_includes error, "drarctl auth login"
        assert_empty server.attachment_records
      end
    end
  end

  def test_create_with_image_and_no_prompt_on_a_tty_still_uploads
    with_server do |server|
      with_temp_file("first.png", "first-bytes") do |first|
        code, output, error = run_with_tty(
          create_args + ["--image=#{first}", "--no-prompt"],
          api_env(server),
          "second.jpg\n",
        )

        assert_equal 0, code
        assert_equal "21", flat_field(output, "id")
        assert_equal(
          "Uploaded image 1 for report 21: id=1 filename=first.png url=#{server.attachment_records[0]["url"].as_s}\n",
          error,
        )
        refute_includes error, "path (blank to skip)"

        calls = attachment_calls(server)
        assert_equal 1, calls.size
        assert_image_call calls[0], "first.png", "image/png", "first-bytes"
      end
    end
  end

  def test_create_rejects_empty_image_flag_before_any_api_call
    with_server do |server|
      code, output, error = run_cli(create_args + ["--image="], signed_out_env(server))

      assert_equal 2, code
      assert_empty output
      assert_includes error, "--image needs a value"
      assert_empty server.calls
    end
  end

  def test_create_rejects_more_than_two_image_flags_before_any_api_call
    with_server do |server|
      code, output, error = run_cli(
        create_args + ["--image=first.png", "--image=second.jpg", "--image=third.png"],
        signed_out_env(server),
      )

      assert_equal 2, code
      assert_empty output
      assert_includes error, "--image may be passed at most 2 times"
      assert_empty server.calls
    end
  end

  def test_create_rejects_invalid_image_paths_before_any_api_call
    with_server do |server|
      missing = File.join(Dir.tempdir, "drarctl-create-images-missing-#{Process.pid}-#{Random::Secure.hex(8)}.jpg")
      with_temp_directory do |directory|
        with_temp_file("empty.jpg", "") do |empty|
          with_temp_file("note.txt", "image-bytes") do |text|
            with_temp_file("clip.mp4", "video-bytes") do |video|
              with_sparse_file("huge.jpg", 100_u64 * 1024_u64 * 1024_u64) do |huge|
                {
                  missing                            => /readable file/i,
                  File.join(directory, "folder.jpg") => /readable file/i,
                  empty                              => /empty/i,
                  text                               => /unsupported file type/i,
                  video                              => /unsupported file type/i,
                  huge                               => /100 MB/,
                }.each do |path, message|
                  code, output, error = run_cli(create_args + ["--image=#{path}"], signed_out_env(server))

                  assert_equal 2, code, path
                  assert_empty output, path
                  assert_match message, error, path
                  assert_empty server.calls, path
                end
              end
            end
          end
        end
      end
    end
  end

  def test_create_with_image_verbose_redacts_tokens_and_invalidates_the_cache
    with_server do |server|
      server.path_headers["/api/fulfillment_reports/21"] = cache_control("max-age=60")

      with_temp_file("first.png", "first-bytes") do |first|
        code, _output, _error = run_cli(create_args + ["--no-prompt", "--verbose"], api_env(server))
        assert_equal 0, code

        code, cached, _error = run_cli(["fulfillment-reports", "get", "21", "--format=json"], api_env(server))
        assert_equal 0, code
        assert_empty JSON.parse(cached)["images"].as_a

        # Re-create report 21 so the create + upload runs against a cached GET
        # for the same id that still holds the empty image list.
        server.fulfillment_report_records.pop

        code, output, error = run_cli(
          create_args + ["--image=#{first}", "--verbose"],
          api_env(server),
        )

        assert_equal 0, code
        assert_includes output, "first.png"
        assert_includes error, "Request method=POST "
        assert_includes error, "Response status=201 Created"
        assert_includes error, "Cache invalidate path=/api/fulfillment_reports"
        refute_includes error, server.access_token
        refute_includes error, server.refresh_token

        attachments = attachment_calls(server)
        assert_equal 1, attachments.size
        assert_image_call attachments[0], "first.png", "image/png", "first-bytes"

        code, output, _error = run_cli(
          ["fulfillment-reports", "get", "21", "--format=json", "--verbose"],
          api_env(server),
        )

        assert_equal 0, code
        refute error.lines.any? { |line| line.includes?("Cache hit") && line.includes?("/api/fulfillment_reports/21") }
        images = JSON.parse(output)["images"].as_a
        assert_equal 1, images.size
        image = JSON.parse(images[0].as_s)
        assert_equal 1, image["id"].as_i
        assert_equal "first.png", image["filename"].as_s
        assert_equal server.attachment_records[0]["url"].as_s, image["url"].as_s
      end
    end
  end
end

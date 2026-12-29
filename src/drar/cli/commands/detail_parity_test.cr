require "http/server"
require "json"
require "minitest/autorun"

require "../../cli"
require "../test_helper"

# :nodoc:
class CLICommandsDetailParityTest < Minitest::Test
  include Drar::CLI::TestHelper

  RESET  = "\e[0m"
  BOLD   = "\e[1m"
  KEY    = "\e[1;34m"
  ACCENT = "\e[1;36m"
  DIM    = "\e[2m"

  # The lines under the *title* heading indented by *indent* spaces, up to the
  # next line indented less, or nil when the heading is absent.
  private def section_lines(output : String, title : String, indent : Int32 = 0) : Array(String)?
    lines = output.lines
    prefix = " " * indent
    start = lines.index { |line| line == "#{prefix}#{title}" }
    return unless start

    body = lines[(start + 1)..]
    stop = body.index { |line| !line.empty? && !line.starts_with?(prefix + "  ") }
    stop ? body[0, stop] : body
  end

  # The top-level scalar lines before the first section heading.
  private def flat_lines(output : String) : Array(String)
    titles = %w[
      request product fulfillment_request fulfillment_reports description
      instructions print_specs curator location progress quality_check
      print_details stl_files images tracking_entries tags mixed
    ]
    output.lines.take_while { |line| !titles.includes?(line.strip) }
  end

  private def markdown_cells(line : String) : Array(String)
    line[1, line.size - 2].split('|').map(&.strip)
  end

  private def seed_cancel_detail(server : Drar::Fake::Server) : Nil
    server.path_failures["/api/fulfillment_requests/10/cancel"] = {
      HTTP::Status::CREATED,
      %({"id":10,"state":"cancelled","request":{"id":1,"product":{"name_uk":"Tourniquet"},"product_variant":{"sku":"MEGA","slug":"Standard","options":[{"variant":"Type","variant_uk":"Тип","variant_en":"Type","value":"Standard","value_uk":"Стандарт","value_en":"Standard"}]}},"reserved":1,"printed":1,"shipped":1,"created_at":"2026-11-30T10:00:00Z","updated_at":"2026-11-30T10:00:00Z"}),
    }
  end

  private def seed_rich_report(server : Drar::Fake::Server) : Nil
    server.fulfillment_report_records << JSON.parse(<<-JSON)
      {
        "id": 22,
        "request": {"id": 1},
        "quantity_sent": 3,
        "fulfillment_request": {
          "id": 10,
          "created_at": "2026-11-30T10:00:00Z",
          "internal_note": null,
          "quality_checks": [
            {"id": 71, "filename": "check-one.jpg", "url": "https://files.example.test/checks/71.jpg"}
          ]
        },
        "images": [
          {"id": 31, "filename": "photo.jpg", "url": "https://files.example.test/attachments/31/photo.jpg"}
        ],
        "tracking_entries": [
          {"id": 41, "tracking_number": "20450000000009", "status": "in_transit"}
        ],
        "created_at": "2026-12-01T09:00:00Z"
      }
      JSON
  end

  def test_shared_request_and_product_sections_match_across_get_and_write_views
    cases = [
      ["requests", "get", "1"],
      ["fulfillment-requests", "get", "10"],
      ["fulfillment-reports", "get", "20"],
      ["fulfillment-reports", "create", "--fulfillment-request-id=10", "--quantity=1"],
      ["fulfillment-reports", "update", "20", "--quantity=5"],
      ["fulfillment-requests", "archive", "10"],
      ["fulfillment-requests", "update", "10", "--reserved=5"],
      ["fulfillment-requests", "cancel", "10"],
    ]

    cases.each do |args|
      with_server do |server|
        seed_cancel_detail(server) if args == ["fulfillment-requests", "cancel", "10"]

        code, output, error = run_cli(args + ["--no-color"], api_env(server))

        assert_equal 0, code, args.join(" ")
        assert_empty error, args.join(" ")
        assert_equal [
          "  name     Tourniquet",
          "  variant  MEGA (Тип: Стандарт)",
          "  options  Тип: Стандарт",
        ], section_lines(output, "product"), args.join(" ")

        if args[0] == "requests"
          assert_nil section_lines(output, "request"), args.join(" ")
        else
          assert_equal ["  id  1"], section_lines(output, "request"), args.join(" ")
          if args[0] == "fulfillment-requests"
            assert_equal flat_lines(output).size, output.lines.index("request"), args.join(" ")
          end
          assert_equal output.lines.index("request").not_nil! + 2, output.lines.index("product"), args.join(" ")
        end

        if args[0] == "fulfillment-reports"
          assert_equal [
            "  id          10",
            "  created_at  2026-11-30T10:00:00Z",
            "  request     1",
            "  product     Tourniquet",
            "  variant     MEGA (Тип: Стандарт)",
            "  options     Тип: Стандарт",
          ], section_lines(output, "fulfillment_request"), args.join(" ")
          assert_equal output.lines.index("fulfillment_request").not_nil! + 7,
            output.lines.index("request"), args.join(" ")
        end
      end
    end
  end

  def test_flat_tables_keep_only_own_scalar_fields_in_fulfillment_views
    [
      ["fulfillment-requests", "get", "10"],
      ["fulfillment-requests", "archive", "10"],
      ["fulfillment-requests", "update", "10", "--reserved=5"],
      ["fulfillment-requests", "cancel", "10"],
    ].each do |args|
      with_server do |server|
        seed_cancel_detail(server) if args.includes?("cancel")

        code, output, error = run_cli(args + ["--no-color"], api_env(server))

        assert_equal 0, code, args.join(" ")
        assert_empty error, args.join(" ")
        expected_flat = if args.includes?("cancel")
                          [
                            "id          10",
                            "state       cancelled",
                            "reserved    1",
                            "printed     1",
                            "shipped     1",
                            "created_at  2026-11-30T10:00:00Z",
                          ]
                        else
                          [
                            "id             10",
                            "state          approved",
                            args.includes?("update") ? "reserved       5" : "reserved       4",
                            "printed        2",
                            "shipped        1",
                            "created_at     2026-11-30T10:00:00Z",
                          ]
                        end
        actual_flat = flat_lines(output)
        assert_equal expected_flat, actual_flat[0, 6], args.join(" ")
        assert_match(/\Aupdated_at\s+\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/, actual_flat[6].to_s, args.join(" "))
        expected_tail = args.includes?("cancel") ? [] of String : ["quality_check  passed"]
        assert_equal expected_tail, actual_flat[7..], args.join(" ")
        refute output.lines.any?(&.starts_with?("request  ")), args.join(" ")
        refute output.lines.any?(&.starts_with?("product  ")), args.join(" ")
        refute output.lines.any?(&.starts_with?("variant  ")), args.join(" ")
        refute output.lines.any?(&.starts_with?("options  ")), args.join(" ")
      end
    end

    with_server do |server|
      code, output, error = run_cli(["fulfillment-reports", "get", "20", "--no-color"], api_env(server))

      assert_equal 0, code
      assert_empty error
      assert_equal [
        "id               20",
        "code             DA261223150735449",
        "quantity_sent    2",
        "ttn              20450000000000",
        "shipping_method  np",
        "created_at       2026-11-30T12:00:00Z",
      ], flat_lines(output)
    end
  end

  def test_shared_sections_in_color_style_keys_titles_and_values
    with_server do |server|
      code, output, error = run_cli(["requests", "get", "1", "--color"], api_env(server))

      assert_equal 0, code
      assert_empty error
      assert_includes output, "#{KEY}id#{RESET}          #{ACCENT}1#{RESET}"
      assert_includes output, "#{BOLD}product#{RESET}\n"
      assert_includes output, "  #{KEY}name#{RESET}     Tourniquet\n"
      assert_includes output, "  #{KEY}variant#{RESET}  MEGA (Тип: Стандарт)\n"
      assert_includes output, "  #{KEY}options#{RESET}  Тип: Стандарт\n"
      refute_includes output, "#{BOLD}request#{RESET}"
    end

    with_server do |server|
      code, output, error = run_cli(
        ["fulfillment-requests", "get", "10", "--color"],
        api_env(server),
      )

      assert_equal 0, code
      assert_empty error
      assert_includes output, "#{KEY}id#{RESET}             #{ACCENT}10#{RESET}"
      assert_includes output, "#{BOLD}request#{RESET}\n"
      assert_includes output, "  #{KEY}id#{RESET}  #{ACCENT}1#{RESET}"
      assert_includes output, "#{BOLD}product#{RESET}\n"
      assert_includes output, "  #{KEY}name#{RESET}     Tourniquet\n"
      assert_includes output, "  #{KEY}variant#{RESET}  MEGA (Тип: Стандарт)\n"
      assert_includes output, "  #{KEY}options#{RESET}  Тип: Стандарт\n"
    end

    with_server do |server|
      code, output, error = run_cli(
        ["fulfillment-reports", "get", "20", "--color"],
        api_env(server),
      )

      assert_equal 0, code
      assert_empty error
      assert_includes output, "#{KEY}id#{RESET}               #{ACCENT}20#{RESET}"
      assert_includes output, "#{BOLD}fulfillment_request#{RESET}\n"
      assert_includes output, "  #{KEY}id#{RESET}          #{ACCENT}10#{RESET}"
      assert_includes output, "  #{KEY}created_at#{RESET}  #{DIM}2026-11-30T10:00:00Z#{RESET}"
      assert_includes output, "  #{KEY}request#{RESET}     #{ACCENT}1#{RESET}"
      assert_includes output, "  #{KEY}product#{RESET}     #{ACCENT}Tourniquet#{RESET}"
      assert_includes output, "  #{KEY}variant#{RESET}     MEGA (Тип: Стандарт)"
      assert_includes output, "  #{KEY}options#{RESET}     Тип: Стандарт"
      assert_includes output, "#{BOLD}request#{RESET}\n"
      assert_includes output, "  #{KEY}id#{RESET}  #{ACCENT}1#{RESET}"
      assert_includes output, "#{BOLD}product#{RESET}\n"
      assert_includes output, "  #{KEY}name#{RESET}     Tourniquet\n"
      assert_includes output, "  #{KEY}variant#{RESET}  MEGA (Тип: Стандарт)\n"
      assert_includes output, "  #{KEY}options#{RESET}  Тип: Стандарт\n"
    end
  end

  def test_report_json_and_markdown_curated_keys_are_contiguous_and_compact
    cases = [
      ["fulfillment-reports", "get", "20"],
      ["fulfillment-reports", "create", "--fulfillment-request-id=10", "--quantity=1"],
      ["fulfillment-reports", "update", "20", "--quantity=5"],
    ]

    cases.each do |args|
      with_server do |server|
        code, output, error = run_cli(args + ["--format=json"], api_env(server))
        parsed = JSON.parse(output)

        assert_equal 0, code, args.join(" ")
        assert_empty error, args.join(" ")
        details = parsed.as_h.keys.select { |key| %w[request product variant options].includes?(key) }
        assert_equal %w[request product variant options], details, args.join(" ")
        assert parsed.as_h.keys.index("request").not_nil! < parsed.as_h.keys.index("fulfillment_request").not_nil!,
          "request details should sit at the original request position:\n#{output}"
        assert_equal "1", parsed["request"].as_s, args.join(" ")
        assert_equal "Tourniquet", parsed["product"].as_s, args.join(" ")
        assert_equal "MEGA (Тип: Стандарт)", parsed["variant"].as_s, args.join(" ")
        assert_equal "Тип: Стандарт", parsed["options"].as_s, args.join(" ")
        assert_equal(
          %({"id":10,"created_at":"2026-11-30T10:00:00Z","request":"1","product":"Tourniquet","variant":"MEGA (Тип: Стандарт)","options":"Тип: Стандарт"}),
          parsed["fulfillment_request"].as_s,
          args.join(" "),
        )
        refute parsed.as_h.has_key?("request_product"), args.join(" ")
        refute parsed.as_h.has_key?("product_variant"), args.join(" ")
        assert_equal 1, server.calls.count { |call| call.method == "GET" && call.path == "/api/requests/1" }, args.join(" ")

        code, output, error = run_cli(args + ["--format=markdown"], api_env(server))
        lines = output.chomp.split("\n")

        assert_equal 0, code, args.join(" ")
        assert_empty error, args.join(" ")
        assert_equal 3, lines.size, args.join(" ")
        headings = markdown_cells(lines[0])
        cells = markdown_cells(lines[2])
        assert_equal %w[request product variant options],
          headings.select { |key| %w[request product variant options].includes?(key) }, args.join(" ")
        assert headings.index("request").not_nil! < headings.index("fulfillment_request").not_nil!, args.join(" ")
        assert_equal "1", cells[headings.index("request").not_nil!], args.join(" ")
        assert_equal "Tourniquet", cells[headings.index("product").not_nil!], args.join(" ")
        assert_equal "MEGA (Тип: Стандарт)", cells[headings.index("variant").not_nil!], args.join(" ")
        assert_equal "Тип: Стандарт", cells[headings.index("options").not_nil!], args.join(" ")
        assert_equal(
          %({"id":10,"created_at":"2026-11-30T10:00:00Z","request":"1","product":"Tourniquet","variant":"MEGA (Тип: Стандарт)","options":"Тип: Стандарт"}),
          cells[headings.index("fulfillment_request").not_nil!],
          args.join(" "),
        )
        assert_equal 2, server.calls.count { |call| call.method == "GET" && call.path == "/api/requests/1" }, args.join(" ")
      end
    end
  end

  def test_fulfillment_request_related_reports_are_curated_in_text_json_and_markdown
    with_server do |server|
      code, output, error = run_cli(
        ["fulfillment-requests", "get", "10", "--format=json"],
        api_env(server),
      )
      parsed = JSON.parse(output)

      assert_equal 0, code
      assert_empty error
      assert_equal %w[
        id state request product variant options reserved printed shipped
        created_at updated_at fulfillment_reports quality_check_passed
      ], parsed.as_h.keys
      reports = parsed["fulfillment_reports"].as_a
      assert_equal 1, reports.size
      report = JSON.parse(reports.first.as_s)
      assert_equal %w[
        id request product variant options code quantity_sent ttn
        shipping_method created_at
      ], report.as_h.keys
      assert_equal 20, report["id"].as_i
      assert_equal "1", report["request"].as_s
      assert_equal "Tourniquet", report["product"].as_s
      assert_equal "MEGA (Тип: Стандарт)", report["variant"].as_s
      assert_equal "Тип: Стандарт", report["options"].as_s
      assert_equal "DA261223150735449", report["code"].as_s
      assert_equal 2, report["quantity_sent"].as_i
      assert_equal "20450000000000", report["ttn"].as_s
      assert_equal "np", report["shipping_method"].as_s
      assert_equal "2026-11-30T12:00:00Z", report["created_at"].as_s
      refute report.as_h.has_key?("fulfillment_request")
      refute_includes reports.first.as_s, "name_uk"
      refute_includes reports.first.as_s, "tracking_entries"
      refute server.calls.any? { |call| call.path == "/api/requests/1" }

      code, output, error = run_cli(
        ["fulfillment-requests", "get", "10", "--format=markdown"],
        api_env(server),
      )
      lines = output.chomp.split("\n")

      assert_equal 0, code
      assert_empty error
      headline = markdown_cells(lines[0])
      row = markdown_cells(lines[2])
      summary = row[headline.index("fulfillment_reports").not_nil!]
      assert_includes summary, "Tourniquet"
      assert_includes summary, "MEGA (Тип: Стандарт)"
      assert_includes summary, "Тип: Стандарт"
      refute_includes summary, "{"
      refute_includes summary, %("id":)
      heading_index = lines.index("## fulfillment_reports").not_nil!
      table_lines = lines[(heading_index + 1)..].select(&.starts_with?("|"))
      assert_equal %w[
        id request product variant options code quantity_sent ttn shipping_method created_at
      ], markdown_cells(table_lines[0])
      assert_equal "Tourniquet", markdown_cells(table_lines[2])[2]
      assert_equal "MEGA (Тип: Стандарт)", markdown_cells(table_lines[2])[3]
      assert_equal "Тип: Стандарт", markdown_cells(table_lines[2])[4]

      code, output, error = run_cli(["fulfillment-requests", "get", "10", "--no-color"], api_env(server))
      assert_equal 0, code
      assert_empty error
      body = section_lines(output, "fulfillment_reports").not_nil!
      entry = body.find(&.starts_with?("  - ")).not_nil!
      assert_match(/\A  - id\s+20\z/, entry)
      assert body.any?(&.matches?(/\A    request\s+1\z/)), body.join("\n")
      assert body.any?(&.matches?(/\A    product\s+Tourniquet\z/)), body.join("\n")
      assert body.any? { |line| line.matches?(/\A    variant\s+MEGA \(Тип: Стандарт\)\z/) }, body.join("\n")
      assert body.any? { |line| line.matches?(/\A    options\s+Тип: Стандарт\z/) }, body.join("\n")
      output.each_line do |line|
        refute_includes line, "{\""
        refute_includes line, "\"id\":"
        refute_includes line, "name_uk"
      end
    end
  end

  def test_embedded_request_with_product_wins_and_partial_embedded_fetches_once
    with_server do |server|
      server.fulfillment_report_records << JSON.parse(<<-JSON)
        {
          "id": 24,
          "request": {
            "id": 1,
            "product": {"name_uk": "Tourniquet"},
            "product_variant": {
              "sku": "MEGA",
              "slug": "Standard",
              "options": [{"variant": "Type", "variant_uk": "Тип", "value": "Standard", "value_uk": "Стандарт"}]
            }
          },
          "fulfillment_request": {"id": 10, "created_at": "2026-11-30T10:00:00Z"},
          "quantity_sent": 2,
          "created_at": "2026-11-30T12:00:00Z"
        }
        JSON

      code, output, error = run_cli(["fulfillment-reports", "get", "24", "--no-color"], api_env(server))

      assert_equal 0, code
      assert_empty error
      assert_equal ["  id  1"], section_lines(output, "request")
      assert_equal [
        "  name     Tourniquet",
        "  variant  MEGA (Тип: Стандарт)",
        "  options  Тип: Стандарт",
      ], section_lines(output, "product")
      assert_equal [
        "  id          10",
        "  created_at  2026-11-30T10:00:00Z",
        "  request     1",
        "  product     Tourniquet",
        "  variant     MEGA (Тип: Стандарт)",
        "  options     Тип: Стандарт",
      ], section_lines(output, "fulfillment_request")
      refute server.calls.any? { |call| call.path == "/api/requests/1" }
    end

    with_server do |server|
      code, output, error = run_cli(
        ["fulfillment-reports", "get", "20", "--format=json"],
        api_env(server),
      )

      assert_equal 0, code
      assert_empty error
      assert_equal 1, server.calls.count { |call| call.method == "GET" && call.path == "/api/requests/1" }
      assert_equal "MEGA (Тип: Стандарт)", JSON.parse(output)["variant"].as_s
    end
  end

  def test_nested_fulfillment_request_section_and_related_reports_consistency
    with_server do |server|
      seed_rich_report(server)

      code, output, error = run_cli(["fulfillment-reports", "get", "22", "--no-color"], api_env(server))

      assert_equal 0, code
      assert_empty error
      titles = %w[fulfillment_request request product images tracking_entries]
      indexes = titles.map { |title| output.lines.index(title) }
      assert_equal indexes, indexes.compact.sort!, "sections should keep curated order:\n#{output}"
      assert_equal [
        "  id          10",
        "  created_at  2026-11-30T10:00:00Z",
        "  request     1",
        "  product     Tourniquet",
        "  variant     MEGA (Тип: Стандарт)",
        "  options     Тип: Стандарт",
      ], section_lines(output, "fulfillment_request").not_nil![0, 6]
      checks = section_lines(output, "quality_checks", indent: 2).not_nil!
      assert_equal "  quality_checks", section_lines(output, "fulfillment_request").not_nil![6]
      assert checks.any?(&.lstrip.matches?(/\A- id\s+71\z/)), checks.join("\n")
      assert checks.any? { |line| line.lstrip.matches?(/\Afilename\s+check-one\.jpg\z/) }, checks.join("\n")
      output.each_line do |line|
        refute_includes line, "{\""
        refute_includes line, "\"id\":"
        refute_includes line, "name_uk"
        refute_includes line, "request_product"
        refute_includes line, "null"
      end
      assert_equal 1, server.calls.count { |call| call.method == "GET" && call.path == "/api/requests/1" }

      code, output, error = run_cli(
        ["fulfillment-reports", "get", "22", "--format=json"],
        api_env(server),
      )
      assert_equal 0, code
      assert_empty error
      parsed = JSON.parse(output)
      curated = JSON.parse(parsed["fulfillment_request"].as_s)
      assert_equal [
        "id", "created_at", "request", "product", "variant", "options", "quality_checks",
      ], curated.as_h.keys
      assert_equal 10, curated["id"].as_i
      assert_equal "2026-11-30T10:00:00Z", curated["created_at"].as_s
      assert_equal "1", curated["request"].as_s
      assert_equal "Tourniquet", curated["product"].as_s
      assert_equal "MEGA (Тип: Стандарт)", curated["variant"].as_s
      assert_equal "Тип: Стандарт", curated["options"].as_s
      refute_includes parsed["fulfillment_request"].as_s, "internal_note"
      assert_equal 2, server.calls.count { |call| call.method == "GET" && call.path == "/api/requests/1" }
    end
  end

  def test_missing_product_variant_and_request_are_omitted_gracefully
    with_server do |server|
      server.fulfillment_report_records << JSON.parse(<<-JSON)
        {
          "id": 25,
          "request": {},
          "quantity_sent": 1,
          "created_at": "2026-12-01T09:00:00Z"
        }
        JSON

      code, output, error = run_cli(["fulfillment-reports", "get", "25", "--no-color"], api_env(server))

      assert_equal 0, code
      assert_empty error
      assert_nil section_lines(output, "request")
      assert_nil section_lines(output, "product")
      assert_nil section_lines(output, "fulfillment_request")
      output.each_line do |line|
        refute_includes line, "null"
        refute_includes line, "{\""
        refute_includes line, "\"id\":"
      end
    end

    with_server do |server|
      server.path_failures["/api/requests/4"] = {
        HTTP::Status::NOT_FOUND,
        %({"success":false,"error":{"code":"not_found","message":"unknown record"}}),
      }
      server.fulfillment_request_records << JSON.parse(%({"id": 14, "state": "approved", "request": {"id": 4}, "reserved": 1, "printed": 0, "shipped": 0, "created_at": "2026-11-30T10:00:00Z", "updated_at": "2026-11-30T10:00:00Z"}))

      code, output, error = run_cli(["fulfillment-requests", "get", "14", "--no-color"], api_env(server))

      assert_equal 0, code
      assert_empty error
      assert_equal ["  id  4"], section_lines(output, "request")
      assert_nil section_lines(output, "product")
      output.each_line do |line|
        refute_includes line, "null"
        refute_includes line, "{\""
        refute_includes line, "\"id\":"
      end
      assert_equal 1, server.calls.count { |call| call.method == "GET" && call.path == "/api/requests/4" }
    end

    with_server do |server|
      server.request_records << JSON.parse(%({"id": 999, "state": "confirmed", "product": {"name_uk": ""}, "product_variant": {"sku": "", "options": [{"variant_uk": "", "value_uk": ""}]}}))

      code, output, error = run_cli(["requests", "get", "999", "--no-color"], api_env(server))

      assert_equal 0, code
      assert_empty error
      assert_nil section_lines(output, "product")
      refute_includes output, "  name  "
      refute_includes output, "  variant  "
      refute_includes output, "  options  "
    end
  end

  def test_product_section_omits_blank_values_and_shows_pressman_images_last
    with_server do |server|
      server.request_records << JSON.parse(<<-JSON)
        {
          "id": 998,
          "state": "confirmed",
          "product": {"name_uk": "Patch"},
          "product_variant": {"sku": "", "options": []},
          "pressman_images": [{"filename": "front.jpg"}, {"filename": "back.jpg"}],
          "created_at": "2026-11-30T10:00:00Z"
        }
        JSON

      code, output, error = run_cli(["requests", "get", "998", "--no-color"], api_env(server))

      assert_equal 0, code
      assert_empty error
      assert_equal [
        "  name             Patch",
        "  pressman_images  front.jpg, back.jpg",
      ], section_lines(output, "product")

      code, output, error = run_cli(["requests", "get", "998", "--color"], api_env(server))

      assert_equal 0, code
      assert_empty error
      assert_includes output, "  #{KEY}name#{RESET}             Patch\n"
      assert_includes output, "  #{KEY}pressman_images#{RESET}  front.jpg, back.jpg\n"
    end
  end

  def test_embedded_variant_and_request_product_fill_product_without_fetching_request
    with_server do |server|
      server.fulfillment_report_records << JSON.parse(<<-JSON)
        {
          "id": 26,
          "request": {
            "id": 1,
            "product_variant": {
              "sku": "MEGA",
              "options": [{"variant": "Тип", "value": "Стандарт"}]
            }
          },
          "fulfillment_request": {"id": 10, "created_at": "2026-11-30T10:00:00Z"},
          "request_product": {"code": "PRD-7", "name": "Tourniquet"},
          "quantity_sent": 2,
          "created_at": "2026-11-30T12:00:00Z"
        }
        JSON

      code, output, error = run_cli(["fulfillment-reports", "get", "26", "--no-color"], api_env(server))

      assert_equal 0, code
      assert_empty error
      assert_equal ["  id  1"], section_lines(output, "request")
      assert_equal [
        "  name     Tourniquet",
        "  variant  MEGA (Тип: Стандарт)",
        "  options  Тип: Стандарт",
      ], section_lines(output, "product")
      assert_equal [
        "  id          10",
        "  created_at  2026-11-30T10:00:00Z",
        "  request     1",
        "  product     Tourniquet",
        "  variant     MEGA (Тип: Стандарт)",
        "  options     Тип: Стандарт",
      ], section_lines(output, "fulfillment_request")
      refute_includes output, "PRD-7"
      refute server.calls.any? { |call| call.path == "/api/requests/1" }

      code, output, error = run_cli(["fulfillment-reports", "get", "26", "--format=json"], api_env(server))

      assert_equal 0, code
      assert_empty error
      parsed = JSON.parse(output)
      assert_equal "1", parsed["request"].as_s
      assert_equal "Tourniquet", parsed["product"].as_s
      assert_equal "MEGA (Тип: Стандарт)", parsed["variant"].as_s
      assert_equal "Тип: Стандарт", parsed["options"].as_s
      assert_equal(
        %({"id":10,"created_at":"2026-11-30T10:00:00Z","request":"1","product":"Tourniquet","variant":"MEGA (Тип: Стандарт)","options":"Тип: Стандарт"}),
        parsed["fulfillment_request"].as_s,
      )
      refute_includes output, "PRD-7"
      refute server.calls.any? { |call| call.path == "/api/requests/1" }
    end
  end

  def test_nested_fulfillment_request_epoch_created_at_is_readable
    with_server do |server|
      server.fulfillment_report_records << JSON.parse(<<-JSON)
        {
          "id": 27,
          "request": {"id": 1, "created_at": "2026-11-30T10:00:00Z"},
          "fulfillment_request": {"id": 10, "created_at": 1764480000},
          "quantity_sent": 2,
          "created_at": "2026-11-30T12:00:00Z"
        }
        JSON

      code, output, error = run_cli(["fulfillment-reports", "get", "27", "--no-color"], api_env(server))

      assert_equal 0, code
      assert_empty error
      assert_equal [
        "  id          10",
        "  created_at  2025-11-30T05:20:00Z",
        "  request     1",
        "  product     Tourniquet",
        "  variant     MEGA (Тип: Стандарт)",
        "  options     Тип: Стандарт",
      ], section_lines(output, "fulfillment_request")
      refute_includes output, "1764480000"

      code, output, error = run_cli(["fulfillment-reports", "get", "27", "--format=json"], api_env(server))

      assert_equal 0, code
      assert_empty error
      parsed = JSON.parse(output)
      assert_equal(
        %({"id":10,"created_at":"2025-11-30T05:20:00Z","request":"1","product":"Tourniquet","variant":"MEGA (Тип: Стандарт)","options":"Тип: Стандарт"}),
        parsed["fulfillment_request"].as_s,
      )
      refute_includes output, "1764480000"
    end
  end
end

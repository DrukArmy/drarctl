require "json"
require "minitest/autorun"

require "./record"

# :nodoc:
class CLIRecordTest < Minitest::Test
  def test_an_array_of_objects_is_kept_as_compact_json
    record = Drar::CLI::Fields.record(JSON.parse(%({"items":[{"id":1},{"id":2}]})))

    items = record["items"]
    assert_instance_of Array(String), items
    assert_equal [%({"id":1}), %({"id":2})], items
  end

  def test_an_array_of_scalars_is_kept_as_strings
    record = Drar::CLI::Fields.record(JSON.parse(%({"tags":["api","sms"]})))

    assert_equal ["api", "sms"], record["tags"]
  end

  def test_a_value_below_a_string_is_nil_rather_than_an_error
    json = JSON.parse(%({"product":"Tourniquet"}))

    assert_nil Drar::CLI::Fields.value(json, "product", "name_uk")
  end

  def test_a_value_below_a_missing_key_is_nil
    json = JSON.parse(%({"product":{"name_uk":"Tourniquet"}}))

    assert_nil Drar::CLI::Fields.value(json, "product", "name")
    assert_nil Drar::CLI::Fields.value(json, "missing", "name_uk")
  end

  def test_a_bigint_id_does_not_overflow
    json = JSON.parse(%({"id":3000000000}))

    assert_equal "3000000000", Drar::CLI::Fields.value(json, "id")
    assert_equal "3000000000", Drar::CLI::Fields.record(json)["id"]
  end

  def test_unwrap_leaves_a_top_level_array_alone
    json = JSON.parse(%([{"id":1},{"id":2}]))
    unwrapped = Drar::CLI::Fields.unwrap(json)

    assert_equal 2, unwrapped.as_a.size
    assert_equal 1, unwrapped.as_a.first["id"].as_i
  end

  def test_unwrap_reads_the_object_under_data
    json = JSON.parse(%({"data":{"id":1,"name":"Foo"}}))
    unwrapped = Drar::CLI::Fields.unwrap(json)

    assert_equal 1, unwrapped["id"].as_i
    assert_equal "Foo", unwrapped["name"].as_s
  end

  def test_an_epoch_expires_at_is_rendered_as_rfc3339
    record = Drar::CLI::Fields.record(JSON.parse(%({"expires_at":1796226934})))

    assert_equal "2026-12-02T15:55:34Z", record["expires_at"]
  end

  def test_an_out_of_range_epoch_expires_at_stays_a_plain_string
    record = Drar::CLI::Fields.record(JSON.parse(%({"expires_at":9223372036854775807})))

    assert_equal "9223372036854775807", record["expires_at"]
  end

  def test_print_specs_are_readable_labels_with_optional_quantities
    specs = Drar::CLI::Fields.print_specs(JSON.parse(%([{"name_uk": "Tourniquet", "quantity": 4}, {"name_en": "Patch", "quantity": 6}, {"name": "Gauze"}, {"id": 7}])))

    assert_equal ["Tourniquet x 4", "Patch x 6", "Gauze", "7"], specs
  end

  def test_print_specs_skip_malformed_entries
    specs = Drar::CLI::Fields.print_specs(JSON.parse(%(["nope", {"name_uk": {"x": 1}, "quantity": 2}, {"quantity": 9}])))

    assert_equal [] of String, specs
  end

  def test_print_specs_of_a_non_array_is_empty
    assert_equal [] of String, Drar::CLI::Fields.print_specs(JSON.parse(%({"name": "nope"})))
    assert_equal [] of String, Drar::CLI::Fields.print_specs(JSON.parse("null"))
  end

  def test_product_code_reads_a_scalar_code
    assert_equal "PRD-1", Drar::CLI::Fields.product_code(JSON.parse(%({"name_uk": "Tourniquet", "code": "PRD-1"})))
    assert_equal "42", Drar::CLI::Fields.product_code(JSON.parse(%({"name_uk": "Tourniquet", "code": 42})))
    assert_equal "PRD-2", Drar::CLI::Fields.product_code(JSON.parse(%({"code": "  PRD-2  "})))
  end

  def test_product_code_ignores_missing_blank_and_non_scalar_codes
    [
      %({"name_uk": "Tourniquet"}),
      %({"code": null}),
      %({"code": ""}),
      %({"code": "   "}),
      %({"code": {"value": "PRD-1"}}),
      %({"code": ["PRD-1"]}),
    ].each do |json|
      assert_nil Drar::CLI::Fields.product_code(JSON.parse(json)), json
    end
    assert_nil Drar::CLI::Fields.product_code(JSON.parse(%("Tourniquet")))
  end

  def test_product_with_code_joins_name_and_code_with_plain_parentheses
    assert_equal "Tourniquet (PRD-1)", Drar::CLI::Fields.product_with_code(JSON.parse(%({"name_uk": "Tourniquet", "code": "PRD-1"})))
    assert_equal "Patch (PRD-2)", Drar::CLI::Fields.product_with_code(JSON.parse(%({"name_uk": "", "name": "Patch", "code": "PRD-2"})))
    assert_equal "Tourniquet (42)", Drar::CLI::Fields.product_with_code(JSON.parse(%({"name_en": "Tourniquet", "code": 42})))
  end

  def test_product_with_code_strips_surrounding_whitespace_from_the_name
    assert_equal "Tourniquet (PRD-1)", Drar::CLI::Fields.product_with_code(JSON.parse(%({"name_uk": "  Tourniquet  ", "code": "PRD-1"})))
  end

  def test_product_with_code_falls_back_to_name_when_code_is_unusable
    [
      %({"name_uk": "Tourniquet"}),
      %({"name_uk": "Tourniquet", "code": null}),
      %({"name_uk": "Tourniquet", "code": ""}),
      %({"name_uk": "Tourniquet", "code": "  "}),
      %({"name_uk": "Tourniquet", "code": {"value": "PRD-1"}}),
      %({"name_uk": "Tourniquet", "code": ["PRD-1"]}),
    ].each do |json|
      assert_equal "Tourniquet", Drar::CLI::Fields.product_with_code(JSON.parse(json)), json
    end
  end

  def test_product_with_code_falls_back_to_code_when_name_is_unusable
    cases = {
      %({"code": "PRD-1"})                                               => "PRD-1",
      %({"name_uk": "", "name": "  ", "name_en": null, "code": "PRD-1"}) => "PRD-1",
      %({"name_uk": {"uk": "Tourniquet"}, "code": 7})                    => "7",
      %({"name_uk": {}, "code": "PRD-1"})                                => "PRD-1",
    }
    cases.each do |json, expected|
      assert_equal expected, Drar::CLI::Fields.product_with_code(JSON.parse(json)), json
    end
  end

  def test_product_with_code_returns_nil_when_both_name_and_code_are_unusable
    [
      %({}),
      %({"name_uk": "", "name": " ", "code": ""}),
      %({"name_uk": {"uk": "Tourniquet"}, "code": ["PRD-1"]}),
      %({"name_uk": null, "code": null}),
    ].each do |json|
      assert_nil Drar::CLI::Fields.product_with_code(JSON.parse(json)), json
    end
    assert_nil Drar::CLI::Fields.product_with_code(JSON.parse("null"))
  end
end

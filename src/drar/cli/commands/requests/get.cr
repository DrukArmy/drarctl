require "../../command"
require "../../curator_contacts"
require "../../request_details"

module Drar
  module CLI
    # Shows every field of one request.
    class RequestsGet < Command
      getter resource : String = "requests"
      getter action : String = "get"
      getter summary : String = "Get one request"
      getter arity : Arity = Arity::One
      getter usage_arguments : String = "<id>"

      def run(options : Options, output : IO) : Int32
        id = id_argument(options)
        api_spec_entries = fetch_print_specs(options.client, id)
        json = options.client.request(id)
        data = Fields.unwrap(json)
        record = Fields.record(data)

        text_output = options.formatter.is_a?(TextFormatter)

        record.delete("product_variant")
        record.delete("highlighted")
        record.delete("request_key")
        record.delete("plastic_return")
        record.delete("address_id")
        record.delete("description")
        record.delete("color")

        CuratorContacts.add_fallback_fields(record, data)
        RequestDetails.add_instruction_fields(record, data)

        print_spec_entries = resolve_print_specs(record, data, text_output, api_spec_entries)

        location = data.as_h?.try { |hash| hash["location"]? }
        country = data.as_h?.try { |hash| hash["country"]? }
        print_details = data.as_h?.try { |hash| hash["print_details"]? }

        record.delete("location") if text_output
        record.delete("country") if text_output && location
        record.delete("address")
        record.delete("print_details") if text_output
        if text_output
          record.delete("plastic_return")
          record.delete("printed")
          record.delete("reserved")
          record.delete("shipped")
          RequestDetails.drop_fields(record)
          CuratorContacts.drop_fields(record, data)
        end

        details = Record.new
        RequestDetails.add_detail_fields(details, data, include_images: true)
        insert_product_details(record, data, details)

        options.formatter.single output, record

        if text_output
          color = options.formatter.as(TextFormatter).color?(output)
          print_text_sections(output, data, print_spec_entries, location, country, print_details, color)
          print_progress_section(output, data, color)
          RequestDetails.print_quality_check(output, data, nil, color)
        end

        EXIT_SUCCESS
      end

      # Inserts the shared product lines after `priority`, when present, or at
      # the original `product` position, in one aligned flat record.
      # Drops raw nested product payloads so a record never carries raw JSON.
      private def drop_nested_product_fields(record : Record, data : JSON::Any) : Nil
        %w[product variant options pressman_images].each do |key|
          raw = data.as_h?.try { |hash| hash[key]? }
          record.delete(key) if raw && (raw.as_h? || raw.as_a?)
        end
      end

      private def insert_product_details(record : Record, data : JSON::Any, details : Record) : Nil
        drop_nested_product_fields(record, data)
        return if details.empty?

        keys = data.as_h?.try(&.keys) || [] of String
        anchor = keys.index("priority") || keys.index("product")
        detail_keys = details.keys

        ordered = Record.new
        inserted = false
        record.each do |name, value|
          next if detail_keys.includes?(name)

          index = keys.index(name)
          if !inserted && anchor && index && index > anchor
            details.each { |key, detail| ordered[key] = detail }
            inserted = true
          end
          ordered[name] = value
        end
        details.each { |key, detail| ordered[key] = detail } unless inserted
        record.clear
        ordered.each { |name, value| record[name] = value }
      end

      private def print_progress_section(output : IO, data : JSON::Any, color : Bool) : Nil
        entries = [] of Tuple(String, String)
        {"printed", "reserved", "shipped"}.each do |key|
          value = Fields.value(data, key)
          entries << {key, value} if value
        end
        return if entries.empty?

        title = section_title("progress", color)
        output.puts title
        width = entries.max_of { |entry_key, _| entry_key.size }
        entries.each do |entry_key, value|
          styled_key = color ? "#{TextFormatter::KEY}#{entry_key}#{TextFormatter::RESET}" : entry_key
          output.puts "  #{TextFormatter.new.ljust_visible(styled_key, width)}  #{value}"
        end
      end

      private def print_text_sections(output : IO, data : JSON::Any, print_spec_entries : Array(JSON::Any), location : JSON::Any?, country : JSON::Any?, print_details : JSON::Any?, color : Bool) : Nil
        RequestDetails.print_description(output, data, color)
        RequestDetails.print_instructions(output, data, color)
        CuratorContacts.print_section(output, data, color)
        print_location(output, location, country, color) if location
        print_section(output, "print_details", print_details, color) if print_details
        RequestDetails.print_print_specs(output, print_spec_entries, color) unless print_spec_entries.empty?
        reports = data.as_h?.try { |hash| hash["fulfillment_reports"]? }
        RequestDetails.print_fulfillment_reports(output, reports, color)
      end

      private def resolve_print_specs(record : Record, data : JSON::Any, text_output : Bool, api_entries : Array(JSON::Any)) : Array(JSON::Any)
        entries = api_entries
        entries = detail_print_specs(data) if entries.empty?
        record.delete("product_print_specs")

        if text_output
          record.delete("stl_files")
        elsif stl_files = RequestDetails.stl_files_field(entries)
          record["stl_files"] = stl_files
        else
          record.delete("stl_files")
        end

        entries = entries.select do |entry|
          !Fields.print_spec_parts(entry).nil? || RequestDetails.has_stl_fields?(entry)
        end

        formatted = Fields.print_specs(entries)
        if text_output || formatted.empty?
          record.delete("print_specs")
        else
          record["print_specs"] = formatted
        end
        entries
      end

      private def detail_print_specs(data : JSON::Any) : Array(JSON::Any)
        specs = data.as_h?.try { |hash| hash["product_print_specs"]? }
        specs.try(&.as_a?) || [] of JSON::Any
      end

      private def fetch_print_specs(client : Client, id : String?) : Array(JSON::Any)
        return [] of JSON::Any unless id

        page = client.request_print_specs(id)
        page.records
      rescue Drar::Error
        [] of JSON::Any
      end

      private def print_section(output : IO, title : String, value : JSON::Any, color : Bool) : Nil
        output.puts section_title(title, color)

        hash = value.as_h?
        return unless hash

        width = hash.keys.max_of(&.size)
        formatter = TextFormatter.new
        hash.each do |entry_key, entry_value|
          text = styled_section_value(entry_key, entry_value, formatter, color)
          styled_key = color ? "#{TextFormatter::KEY}#{entry_key}#{TextFormatter::RESET}" : entry_key
          output.puts "  #{formatter.ljust_visible(styled_key, width)}  #{text}"
        end
      end

      private def section_title(title : String, color : Bool) : String
        color ? "#{TextFormatter::BOLD}#{title}#{TextFormatter::RESET}" : title
      end

      private def styled_section_value(entry_key : String, entry_value : JSON::Any, formatter : TextFormatter, color : Bool) : String
        if entry_key == "filament_type_ids" && (array = entry_value.as_a?)
          return array.map do |item|
            name = RequestDetails.filament_type_name(item)
            color ? formatter.style_cell(entry_key, name) : name
          end.join(", ")
        end

        if array = entry_value.as_a?
          return array.compact_map do |item|
            text = Fields.scalar(item) || item.to_json
            color ? formatter.style_cell(entry_key, text) : text
          end.join(", ")
        end

        text = Fields.scalar(entry_value) || entry_value.to_json
        color ? formatter.style_cell(entry_key, text) : text
      end

      private def print_location(output : IO, location : JSON::Any, country : JSON::Any?, color : Bool) : Nil
        output.puts section_title("location", color)

        entries = location_entries(location, country)
        return if entries.empty?

        width = entries.max_of { |entry_key, _| entry_key.size }
        formatter = TextFormatter.new
        entries.each do |entry_key, value|
          text = Fields.scalar(value) || value.to_json
          styled_key = color ? "#{TextFormatter::KEY}#{entry_key}#{TextFormatter::RESET}" : entry_key
          output.puts "  #{formatter.ljust_visible(styled_key, width)}  #{text}"
        end
      end

      private def location_entries(location : JSON::Any, country : JSON::Any?) : Array(Tuple(String, JSON::Any))
        entries = [] of Tuple(String, JSON::Any)
        location.as_h?.try &.each { |key, value| entries << {key, value} }
        entries << {"country", country} if country
        entries
      end
    end

    register RequestsGet.new
  end
end

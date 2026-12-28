require "../../../client"
require "../../record"
require "../../curator_contacts"
require "../../request_details"

module Drar
  module CLI
    # The curated record the fulfillment-request commands print.
    module FulfillmentRequestRecords
      extend self

      # Curator source fields kept on the record for JSON and markdown.
      CURATOR_KEYS = %w[curators_contact_info curator curator_id contact user]

      # Fields that mark a response as a fulfillment-request detail payload
      # rather than a success envelope like `{"success":true,"message":"Success!"}`.
      DETAIL_KEYS = %w[state request reserved printed shipped created_at updated_at]

      # Whether *json* carries a fulfillment-request record worth rendering,
      # rather than a success envelope or a partial one.
      def detail?(json : JSON::Any) : Bool
        hash = Fields.unwrap(json).as_h?
        return false unless hash
        return false if hash["success"]?.try(&.as_bool?) == true
        return false unless hash.has_key?("id")

        DETAIL_KEYS.count { |key| hash.has_key?(key) } >= 2
      end

      def record(
        json : JSON::Any,
        print_specs : Array(JSON::Any) = [] of JSON::Any,
        reports : Array(JSON::Any)? = nil,
        request : JSON::Any? = nil,
      ) : Record
        json = Fields.unwrap(json)
        request = request || Fields.node(json, "request")
        record = Record{
          "id"      => Fields.value(json, "id"),
          "state"   => Fields.value(json, "state"),
          "request" => (request.try { |item| Fields.text_field(item, "id") } || Fields.value(json, "request", "id")),
          "product" => product_name(request),
        }
        if variant_value = variant(request)
          record["variant"] = variant_value
        end
        if options_text = RequestDetails.variant_options(request)
          record["options"] = options_text
        end
        record["reserved"] = Fields.value(json, "reserved")
        record["printed"] = Fields.value(json, "printed")
        record["shipped"] = Fields.value(json, "shipped")
        record["created_at"] = Fields.value(json, "created_at")
        record["updated_at"] = Fields.value(json, "updated_at")
        add_print_specs_field(record, print_specs)
        add_curator_fields(record, request)
        RequestDetails.add_description_fields(record, request)
        RequestDetails.add_instruction_fields(record, request)
        if reports
          RequestDetails.add_fulfillment_reports_field(record, reports)
        else
          RequestDetails.add_fulfillment_reports_field(record, json)
        end
        RequestDetails.add_quality_check_field(record, json, request)
        record
      end

      # Writes one fulfillment request. Text keeps the flat summary and appends
      # curated sections when the payload provides their fields; JSON and
      # markdown keep the structured values.
      def single(
        client : Client,
        formatter : Formatter,
        output : IO,
        json : JSON::Any,
      ) : Nil
        data = Fields.unwrap(json)
        request = Fields.node(data, "request")
        print_specs = print_specs_for(client, request)
        reports = RequestDetails.curate_fulfillment_reports(related_reports(client, data))
        curated = FulfillmentRequestRecords.record(data, print_specs, reports, request)

        if formatter.is_a?(TextFormatter)
          CuratorContacts.drop_fields(curated, request)
          RequestDetails.drop_fields(curated)
          if state = RequestDetails.quality_check_state(RequestDetails.quality_check_value(data, request))
            curated["quality_check"] = state
          end
          formatter.single output, curated
          color = formatter.as(TextFormatter).color?(output)
          RequestDetails.print_description(output, request, color)
          RequestDetails.print_instructions(output, request, color)
          RequestDetails.print_print_specs(output, print_specs, color)
          CuratorContacts.print_section(output, request, color)
          RequestDetails.print_fulfillment_reports(output, reports, color)
        elsif formatter.is_a?(MarkdownFormatter)
          markdown = curated.dup
          if reports.empty?
            markdown.delete("fulfillment_reports")
          else
            markdown["fulfillment_reports"] = RequestDetails.fulfillment_report_summaries(reports)
          end
          formatter.single output, markdown
          RequestDetails.print_markdown_fulfillment_reports(output, reports, formatter) unless reports.empty?
        else
          formatter.single output, curated
        end
      end

      # The reports embedded in the fulfillment request, or the related ones
      # from the reports list when the detail payload leaves the field out.
      private def related_reports(client : Client, data : JSON::Any) : Array(JSON::Any)
        hash = data.as_h?
        return [] of JSON::Any unless hash

        if hash.has_key?("fulfillment_reports")
          return hash["fulfillment_reports"]?.try(&.as_a?) || [] of JSON::Any
        end

        id = Fields.text_field(data, "id")
        return [] of JSON::Any unless id

        fetch_related_reports(client, id)
      end

      private def fetch_related_reports(client : Client, id : String) : Array(JSON::Any)
        records = [] of JSON::Any
        page_number = 1

        loop do
          page = client.fulfillment_reports(
            page: page_number,
            per_page: Drar::MAX_PAGE_SIZE,
            filters: {"fulfillment_request_id" => id},
          )
          records.concat(page.records)
          break if page.records.empty?
          break if page.records.size < Drar::MAX_PAGE_SIZE
          break if page.total_pages > 0 && page_number >= page.total_pages
          break if page.total_count > 0 && records.size >= page.total_count

          page_number += 1
        end

        records.select { |record| related_report?(record, id) }
      rescue ex : UnauthorizedError
        raise ex
      rescue ClientError
        [] of JSON::Any
      end

      # Whether *record* belongs to the fulfillment request *id* through its
      # top-level id or nested reference.
      private def related_report?(record : JSON::Any, id : String) : Bool
        if request_id = Fields.text_field(record, "fulfillment_request_id")
          return request_id == id
        end
        nested = Fields.node(record, "fulfillment_request")
        if nested
          nested_id = Fields.text_field(nested, "id")
          return nested_id == id if nested_id
        end

        false
      end

      private def print_specs_for(client : Client, request : JSON::Any?) : Array(JSON::Any)
        return [] of JSON::Any unless request
        if embedded = embedded_print_specs(request)
          return embedded
        end
        return [] of JSON::Any unless Fields.text_field(request, "type") == "print"

        request_id = Fields.text_field(request, "id")
        return [] of JSON::Any unless request_id

        client.request_print_specs(request_id).records
      rescue ex : UnauthorizedError
        raise ex
      rescue ClientError
        [] of JSON::Any
      end

      private def embedded_print_specs(request : JSON::Any) : Array(JSON::Any)?
        hash = request.as_h?
        return unless hash

        %w[product_print_specs print_specs].each do |key|
          value = hash[key]?
          next unless value
          if entries = value.as_a?
            return entries
          end
        end
        nil
      end

      private def add_print_specs_field(record : Record, print_specs : Array(JSON::Any)) : Nil
        formatted = Fields.print_specs(print_specs)
        record["print_specs"] = formatted unless formatted.empty?
      end

      private def add_curator_fields(record : Record, request : JSON::Any?) : Nil
        hash = request.try(&.as_h?)
        return unless hash

        CURATOR_KEYS.each do |key|
          value = hash[key]?
          next unless value

          field = Fields.field(key, value)
          record[key] = field if usable?(field)
        end

        CuratorContacts.add_fallback_fields(record, request)
      end

      private def usable?(field : Field) : Bool
        case field
        when String        then !field.empty?
        when Array(String) then !field.empty?
        else                    false
        end
      end

      private def resolve_request(client : Client, data : JSON::Any) : JSON::Any?
        embedded = Fields.node(data, "request")
        if embedded && (Fields.node(embedded, "product") || Fields.node(embedded, "product_variant"))
          return embedded
        end

        id = Fields.text_field(data, "request_id") ||
             embedded.try { |item| Fields.text_field(item, "id") } ||
             Fields.value(data, "request", "id")
        return embedded unless id

        client.request(id)
      rescue Drar::Error
        embedded
      end

      private def product_name(request : JSON::Any?) : String?
        product = request.try { |item| Fields.node(item, "product") }
        return unless product

        Fields.product_name(product)
      end

      private def variant(request : JSON::Any?) : String?
        product_variant = request.try { |item| Fields.node(item, "product_variant") }
        return unless product_variant

        Fields.variant(product_variant)
      end
    end
  end
end

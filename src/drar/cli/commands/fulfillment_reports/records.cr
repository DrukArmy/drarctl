require "../../command"
require "../../../client"
require "../../record"
require "../../formatters/text"
require "../../sectioned_view"
require "../../request_details"

module Drar
  module CLI
    # The detail view the fulfillment-report commands print.
    module FulfillmentReportRecords
      extend self

      # Writes one fulfillment report: every field for JSON and markdown, and
      # a sectioned view for text.
      def single(client : Client, formatter : Formatter, output : IO, json : JSON::Any) : Nil
        data = Fields.unwrap(json)
        request = RequestDetails.resolve_request(client, data)
        record = build_record(data, request)

        if formatter.is_a?(TextFormatter)
          text_record = record.dup
          %w[request product variant options].each { |key| text_record.delete(key) }
          TextView.new(formatter, output).print(text_record, RequestDetails.curate_report_data(data, request), request)
        else
          formatter.single output, record
        end
      end

      # Builds the curated record, resolving request/product/variant details
      # consistently with the other request views.
      private def build_record(data : JSON::Any, request : JSON::Any?) : Record
        record = Fields.record(data)

        # Replace the raw request and product payloads with curated labels.
        %w[request request_product product_variant product variant options].each { |key| record.delete(key) }
        if fulfillment = data.as_h?.try { |entries| entries["fulfillment_request"]? }
          if curated = RequestDetails.curate_fulfillment_request_object(fulfillment, request)
            record["fulfillment_request"] = curated.to_json
          else
            record.delete("fulfillment_request")
          end
        end

        details = Record.new
        if id = RequestDetails.request_id(data, request)
          details["request"] = id
        end
        RequestDetails.add_detail_fields(details, request)
        insert_details(record, data, details)
      end

      # Inserts *details* before the first related reference in *data*, or at
      # the end, so every report view keeps one field order.
      private def insert_details(record : Record, data : JSON::Any, details : Record) : Record
        return record if details.empty?

        keys = data.as_h?.try(&.keys) || [] of String
        anchor = %w[request fulfillment_request].min_by? { |key| keys.index(key) || Int32::MAX }
        anchor = nil unless anchor && keys.includes?(anchor)

        ordered = Record.new
        inserted = false
        keys.each do |name|
          if name == anchor
            details.each { |key, detail| ordered[key] = detail }
            inserted = true
          end
          if value = record[name]?
            ordered[name] = value
          end
        end
        details.each { |key, detail| ordered[key] = detail } unless inserted
        record.each { |name, value| ordered[name] = value unless ordered.has_key?(name) }
        ordered
      end

      # The text view: the scalar fields as an aligned table, then curated
      # sections for the fulfillment request, shared request/product details,
      # and any remaining nested objects or arrays.
      private class TextView
        def initialize(@formatter : TextFormatter, @output : IO)
          @color = @formatter.color?(@output)
        end

        def print(record : Record, data : JSON::Any, request : JSON::Any?) : Nil
          scalars = Record.new
          fulfillment_request : JSON::Any? = nil
          sections = [] of Tuple(String, JSON::Any)
          hash = data.as_h?

          record.each do |name, value|
            nested = hash.try { |entries| entries[name]? }
            if nested && complex?(nested)
              if name == "fulfillment_request"
                fulfillment_request = nested
              else
                sections << {name, nested}
              end
            else
              scalars[name] = value
            end
          end

          @formatter.single @output, scalars
          if value = fulfillment_request
            SectionedView.section @output, "fulfillment_request", value, 0, @formatter, @color
          end
          RequestDetails.print_request_details @output, request, @color
          sections.each do |name, nested_value|
            SectionedView.section @output, name, nested_value, 0, @formatter, @color
          end
        end

        private def complex?(value : JSON::Any) : Bool
          !value.as_h?.nil? || !value.as_a?.nil?
        end
      end
    end
  end
end

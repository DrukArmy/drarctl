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
        request = resolve_request(client, data)
        record = build_record(data, request)

        if formatter.is_a?(TextFormatter)
          TextView.new(formatter, output).print(record, data)
        else
          formatter.single output, record
        end
      end

      # Builds the curated record, resolving request/product/variant details
      # consistently with the other request views.
      private def build_record(data : JSON::Any, request : JSON::Any?) : Record
        record = Fields.record(data)

        # Replace the raw request object with its id.
        record.delete("request")
        record.delete("request_product")
        record.delete("product_variant")
        if request_id = request_id_value(data, request)
          record["request"] = request_id
        end

        product_name = request.try { |item| Fields.node(item, "product") }.try { |product| Fields.product_name(product) }
        record.delete("product")
        record["product"] = product_name if product_name

        variant_value = request.try { |item| Fields.node(item, "product_variant") }.try { |variant| Fields.variant(variant) }
        record.delete("variant")
        record["variant"] = variant_value if variant_value

        if options_text = RequestDetails.variant_options(request)
          record.delete("options")
          record["options"] = options_text
        end

        record
      end

      private def resolve_request(client : Client, data : JSON::Any) : JSON::Any?
        # Prefer an embedded request that already carries product/variant.
        embedded = Fields.node(data, "request")
        if embedded && (Fields.node(embedded, "product") || Fields.node(embedded, "product_variant"))
          return embedded
        end

        # Fall back to a partial embedded request or request_id.
        id = Fields.text_field(data, "request_id") ||
             embedded.try { |item| Fields.text_field(item, "id") } ||
             Fields.value(data, "request", "id")
        return unless id

        client.request(id)
      rescue Drar::Error
        embedded
      end

      private def request_id_value(data : JSON::Any, request : JSON::Any?) : String?
        Fields.text_field(data, "request_id") ||
          request.try { |item| Fields.text_field(item, "id") } ||
          Fields.value(data, "request", "id")
      end

      # The text view: the scalar fields as an aligned table, then one section
      # per nested object or array.
      private class TextView
        def initialize(@formatter : TextFormatter, @output : IO)
          @color = @formatter.color?(@output)
        end

        def print(record : Record, data : JSON::Any) : Nil
          scalars = Record.new
          sections = [] of Tuple(String, JSON::Any)
          hash = data.as_h?

          record.each do |name, value|
            nested = hash.try { |entries| entries[name]? }
            if nested && complex?(nested)
              sections << {name, nested}
            else
              scalars[name] = value
            end
          end

          @formatter.single @output, scalars
          sections.each do |name, value|
            SectionedView.section @output, name, value, 0, @formatter, @color
          end
        end

        private def complex?(value : JSON::Any) : Bool
          !value.as_h?.nil? || !value.as_a?.nil?
        end
      end
    end
  end
end

# frozen_string_literal: true

# Copyright The OpenTelemetry Authors
#
# SPDX-License-Identifier: Apache-2.0

require 'json'
require_relative 'responses'

module OpenTelemetry
  module Instrumentation
    module OpenAI
      module Patches
        # Builds one correlated GenAI details event for an opted-in Responses request.
        class ResponsesContent
          include Responses

          TOOL_ITEM_ROLES = { 'function_call' => 'assistant', 'function_call_output' => 'tool' }.freeze

          def initialize(body, attributes)
            @attributes = attributes.slice('gen_ai.operation.name', 'gen_ai.provider.name', 'gen_ai.request.model', 'gen_ai.request.stream')
            conversation = get_property_value(body, :conversation)
            conversation = get_property_value(conversation, :id) unless conversation.is_a?(String)
            @attributes['gen_ai.conversation.id'] = conversation if conversation
            instructions = get_property_value(body, :instructions)
            add_content('gen_ai.system_instructions', text_parts(instructions)) if instructions.is_a?(String)
            add_content('gen_ai.input.messages', input_messages(get_property_value(body, :input)))
            add_content('gen_ai.tool.definitions', function_definitions(get_property_value(body, :tools)))
          end

          # Records only output supplied by the provider, never reconstructed stream deltas.
          def record_output(response)
            return unless response

            @attributes.merge!(response_attributes(response))
            items = get_property_value(response, :output)
            return unless items.is_a?(Array)

            parts = items.flat_map { |item| item_parts(item) }
            return if parts.empty?

            finish_reason = get_property_value(get_property_value(response, :incomplete_details), :reason)&.to_s
            finish_reason ||= 'tool_calls' if parts.any? { |part| part[:type] == 'tool_call' }
            add_content('gen_ai.output.messages', [{ role: 'assistant', parts: parts, finish_reason: finish_reason }.compact])
          end

          # Uses the inference span's context even if iteration happens in another context.
          def emit(span, error_type: nil)
            @attributes['error.type'] = error_type if error_type
            Instrumentation.instance.logger.on_emit(
              timestamp: Time.now,
              severity_text: 'DEBUG',
              severity_number: OpenTelemetry::Logs::SeverityNumber::SEVERITY_NUMBER_DEBUG,
              event_name: 'gen_ai.client.inference.operation.details',
              attributes: @attributes,
              context: OpenTelemetry::Trace.context_with_span(span)
            )
          end

          private

          # Ruby Logs SDK 0.8 does not accept structured log attributes.
          def add_content(key, value)
            @attributes[key] = JSON.generate(value) unless value.empty?
          end

          def input_messages(input)
            return [{ role: 'user', parts: text_parts(input) }] if input.is_a?(String)
            return [] unless input.is_a?(Array)

            input.filter_map do |item|
              role = get_property_value(item, :role)&.to_s
              type = get_property_value(item, :type).to_s
              role ||= TOOL_ITEM_ROLES[type]
              parts = item_parts(item)
              { role: role, parts: parts } if role && !parts.empty?
            end
          end

          def item_parts(item)
            case get_property_value(item, :type).to_s
            when 'function_call'
              [{
                type: 'tool_call', id: get_property_value(item, :call_id), name: get_property_value(item, :name),
                arguments: parse_arguments(get_property_value(item, :arguments))
              }.compact]
            when 'function_call_output'
              output = get_property_value(item, :output)
              [{ type: 'tool_call_response', id: get_property_value(item, :call_id), response: output.is_a?(String) ? output : text_parts(output) }.compact]
            when '', 'message'
              text_parts(get_property_value(item, :content))
            else
              []
            end
          end

          def text_parts(content)
            return [{ type: 'text', content: content }] if content.is_a?(String)
            return [] unless content.is_a?(Array)

            content.filter_map do |part|
              case get_property_value(part, :type).to_s
              when 'input_text', 'output_text'
                { type: 'text', content: get_property_value(part, :text) }.compact
              when 'refusal'
                { type: 'text', content: get_property_value(part, :refusal) }.compact
              end
            end
          end

          def parse_arguments(arguments)
            arguments.is_a?(String) ? JSON.parse(arguments) : arguments
          rescue JSON::ParserError
            arguments
          end

          def function_definitions(tools)
            return [] unless tools.is_a?(Array)

            tools.filter_map do |tool|
              next unless get_property_value(tool, :type).to_s == 'function'

              {
                type: 'function', name: get_property_value(tool, :name), description: get_property_value(tool, :description),
                parameters: get_property_value(tool, :parameters)
              }.compact
            end
          end
        end
      end
    end
  end
end

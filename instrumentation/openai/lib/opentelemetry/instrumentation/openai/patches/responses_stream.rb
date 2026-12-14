# frozen_string_literal: true

# Copyright The OpenTelemetry Authors
#
# SPDX-License-Identifier: Apache-2.0

require_relative 'responses'

module OpenTelemetry
  module Instrumentation
    module OpenAI
      module Patches
        # Traces typed Responses events without buffering deltas.
        class ResponsesStream
          include Responses

          def initialize(stream, span, start_time, content: nil)
            @stream = stream
            @span = span
            @start_time = start_time
            @content = content
          end

          # The SDK's higher-level Responses stream only propagates close to fused enumerators.
          def wrap
            stream = ::OpenAI::Internal::Util.fused_enum(events) { close }
            stream.define_singleton_method(:close) { ::OpenAI::Internal::Util.close_fused!(self) }
            stream.define_singleton_method(:to_enum) { self }
            stream.singleton_class.alias_method(:enum_for, :to_enum)
            stream.define_singleton_method(:each) do |&block|
              raise ArgumentError, 'A block must be given to #each' unless block

              super(&block)
            end
            forward_metadata(stream)
            stream
          end

          private

          def forward_metadata(stream)
            source = @stream
            %i[status headers last_response _request_id].each do |method|
              stream.define_singleton_method(method) { source.public_send(method) } if source.respond_to?(method)
            end
          end

          def events
            Enumerator.new do |yielder|
              @stream.each do |event|
                record_event(event) if @span.recording? || @content
                yielder << event
              end
            rescue StandardError => e
              @error_type = e.class.name
              @span.set_attribute('error.type', @error_type)
              @span.record_exception(e)
              @span.status = OpenTelemetry::Trace::Status.error(e.message)
              raise
            end
          end

          def record_event(event)
            if @start_time
              @span.set_attribute('gen_ai.response.time_to_first_chunk', Process.clock_gettime(Process::CLOCK_MONOTONIC) - @start_time)
              @start_time = nil
            end

            type = get_property_value(event, :type).to_s
            response = get_property_value(event, :response)
            case type
            when 'response.completed', 'response.failed', 'response.incomplete'
              @span.add_attributes(response_attributes(response))
              @content&.record_output(response)
              if type != 'response.completed'
                @error_type = type
                @span.set_attribute('error.type', type)
                @span.status = OpenTelemetry::Trace::Status.error
              end
            else
              @span.add_attributes(response_attributes(response, include_usage: false)) if response && @span.recording?
            end
          end

          def close
            return if @closed

            @closed = true
            begin
              @stream.close
            ensure
              begin
                @content&.emit(@span, error_type: @error_type)
              ensure
                @span.finish
              end
            end
          end
        end
      end
    end
  end
end

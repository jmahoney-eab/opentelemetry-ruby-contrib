# frozen_string_literal: true

# Copyright The OpenTelemetry Authors
#
# SPDX-License-Identifier: Apache-2.0

require_relative 'utils'

module OpenTelemetry
  module Instrumentation
    module OpenAI
      module Patches
        # Attributes shared by Responses API results and terminal stream events.
        module Responses
          include Utils

          private

          def response_attributes(response, include_usage: true)
            tokens = get_property_value(response, :usage) if include_usage
            {
              'gen_ai.response.model' => get_property_value(response, :model),
              'gen_ai.response.id' => get_property_value(response, :id),
              'openai.response.service_tier' => get_property_value(response, :service_tier)&.to_s,
              'gen_ai.usage.input_tokens' => get_property_value(tokens, :input_tokens),
              'gen_ai.usage.output_tokens' => get_property_value(tokens, :output_tokens)
            }.compact
          end
        end
      end
    end
  end
end

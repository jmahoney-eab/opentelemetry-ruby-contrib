# frozen_string_literal: true

# Copyright The OpenTelemetry Authors
#
# SPDX-License-Identifier: Apache-2.0

require 'test_helper'

require_relative '../../../../../lib/opentelemetry/instrumentation/openai'

describe 'OpenAI Responses API instrumentation' do
  let(:instrumentation) { OpenTelemetry::Instrumentation::OpenAI::Instrumentation.instance }
  let(:client) { OpenAI::Client.new(api_key: 'test-token', max_retries: 0) }
  let(:params) { { model: 'gpt-4o', input: 'Hello!' } }
  let(:response) do
    {
      id: 'resp_1', object: 'response', created_at: 1_750_000_000, model: 'gpt-4o-2024-08-06',
      status: 'completed', output: [], parallel_tool_calls: true, tool_choice: 'auto', tools: [],
      usage: {
        input_tokens: 7, input_tokens_details: { cached_tokens: 0 },
        output_tokens: 0, output_tokens_details: { reasoning_tokens: 0 }, total_tokens: 7
      }
    }
  end

  before do
    EXPORTER.reset
    LOG_EXPORTER.reset
  end

  after do
    instrumentation.instance_variable_set(:@installed, false)
  end

  def spans
    EXPORTER.finished_spans
  end

  def stub_response(body)
    stub_request(:post, 'https://api.openai.com/v1/responses')
      .to_return(status: 200, body: body.to_json, headers: { 'Content-Type' => 'application/json' })
  end

  def stub_stream(terminal_type, body)
    created = response.merge(status: 'in_progress', usage: nil)
    events = [
      { type: 'response.created', sequence_number: 0, response: created },
      { type: terminal_type, sequence_number: 1, response: body }
    ]
    sse = events.map { |event| "event: #{event[:type]}\ndata: #{event.to_json}\n\n" }.join
    stub_request(:post, 'https://api.openai.com/v1/responses')
      .to_return(status: 200, body: sse, headers: { 'Content-Type' => 'text/event-stream', 'x-request-id' => 'req_1' })
  end

  def assert_no_usage
    _(spans.fetch(0).attributes.keys.grep(/^gen_ai\.usage\./)).must_be_empty
  end

  def assert_usage(output_tokens: 0)
    _(spans.size).must_equal 1
    _(spans.first.attributes['gen_ai.usage.input_tokens']).must_equal 7
    _(spans.first.attributes['gen_ai.usage.output_tokens']).must_equal output_tokens
  end

  it 'records model, response ID, and usage on a single span for create' do
    instrumentation.install
    stub_response(response)

    _(client.responses.create(**params).id).must_equal 'resp_1'

    assert_usage
    attributes = spans.first.attributes
    _(spans.first.name).must_equal 'responses gpt-4o'
    _(attributes['gen_ai.operation.name']).must_equal 'responses'
    _(attributes['openai.api.type']).must_equal 'responses'
    _(attributes['gen_ai.response.id']).must_equal 'resp_1'
    _(attributes['gen_ai.response.model']).must_equal 'gpt-4o-2024-08-06'
    _(instrumentation.config[:capture_content]).must_equal false
    _(LOG_EXPORTER.emitted_log_records).must_be_empty
  end

  it 'omits usage when create does not report it' do
    instrumentation.install
    stub_response(response.reject { |key| key == :usage })

    client.responses.create(**params)

    assert_no_usage
  end

  it 'passes typed events through and records final usage after iteration' do
    instrumentation.install
    stub_stream('response.completed', response.merge(usage: response[:usage].merge(output_tokens: 3, total_tokens: 10)))
    stream = client.responses.stream(**params)
    events = []
    _(stream.headers['x-request-id']).must_equal 'req_1' if stream.respond_to?(:last_response)
    _(spans).must_be_empty

    stream.each do |event|
      _(spans).must_be_empty
      events << event
    end

    _(events.map { |event| event.type.to_s }).must_equal %w[response.created response.completed]
    _(events.first).must_be_kind_of OpenAI::Models::Responses::ResponseCreatedEvent
    _(events.last.response).must_be_same_as stream.get_final_response
    assert_usage(output_tokens: 3)
    attributes = spans.first.attributes
    _(attributes['gen_ai.request.stream']).must_equal true
    _(attributes['gen_ai.response.id']).must_equal 'resp_1'
    _(attributes['gen_ai.response.model']).must_equal 'gpt-4o-2024-08-06'
    _(attributes['gen_ai.response.time_to_first_chunk']).must_be :>=, 0
    _(spans.first.status.code).must_equal OpenTelemetry::Trace::Status::UNSET
  end

  it 'omits usage for a terminal event without usage' do
    instrumentation.install
    stub_stream('response.completed', response.merge(usage: nil))

    client.responses.stream_raw(**params).to_enum.to_a

    assert_no_usage
  end

  %w[failed incomplete].each do |status|
    it "marks a #{status} terminal response as an error without raising" do
      instrumentation.install
      type = "response.#{status}"
      stub_stream(type, response.merge(status: status))

      event = client.responses.stream(**params).to_a.last

      _(event.type.to_s).must_equal type
      assert_usage
      _(spans.first.status.code).must_equal OpenTelemetry::Trace::Status::ERROR
      _(spans.first.attributes['error.type']).must_equal type
    end
  end

  it 'finishes on early exit and does not finish again when the stream is closed' do
    instrumentation.install
    stub_stream('response.completed', response)
    stream = client.responses.stream(**params)

    result = stream.each { |event| break event.type } # rubocop:disable Lint/UnreachableLoop

    _(result.to_s).must_equal 'response.created'
    _(spans.size).must_equal 1
    assert_no_usage
    stream.close
    _(spans.size).must_equal 1
  end

  it 'finishes when a stream is closed before iteration' do
    instrumentation.install
    stub_stream('response.completed', response)
    stream = client.responses.stream(**params)

    2.times { stream.close }

    _(spans.size).must_equal 1
    assert_no_usage
  end

  it 'records and re-raises a consumer error' do
    instrumentation.install
    stub_stream('response.completed', response)
    stream = client.responses.stream(**params)
    error = RuntimeError.new('consumer failed')

    consume = ->(_event) { raise error }
    _(assert_raises(RuntimeError) { stream.each(&consume) }).must_be_same_as error

    _(spans.size).must_equal 1
    _(spans.first.status.code).must_equal OpenTelemetry::Trace::Status::ERROR
    _(spans.first.attributes['error.type']).must_equal 'RuntimeError'
    _(spans.first.events.map(&:name)).must_equal ['exception']
  end

  it 'records and re-raises an SDK streaming error' do
    instrumentation.install
    stub_request(:post, 'https://api.openai.com/v1/responses')
      .to_return(status: 200, body: "data: {\"error\":{\"message\":\"stream failed\"}}\n\n",
                 headers: { 'Content-Type' => 'text/event-stream' })

    error = assert_raises(OpenAI::Errors::APIError) { client.responses.stream_raw(**params).to_a }

    _(spans.size).must_equal 1
    _(spans.first.status.code).must_equal OpenTelemetry::Trace::Status::ERROR
    _(spans.first.attributes['error.type']).must_equal error.class.name
  end

  it 'leaves both paths uninstrumented when responses is not allowed' do
    instrumentation.install(allowed_operations: %w[chat])
    stub_response(response)

    _(client.responses.create(**params).id).must_equal 'resp_1'
    stub_stream('response.completed', response)
    _(client.responses.stream(**params).get_final_response.id).must_equal 'resp_1'
    _(spans).must_be_empty
  end
end

# frozen_string_literal: true

require 'rails_helper'

RSpec.describe LocalInferenceApi::LlamaCppBackend do
  include ActiveSupport::Testing::TimeHelpers

  let(:model_name) { 'qwen4' }
  let(:config) do
    ActiveSupport::OrderedOptions[
      backend: 'llama_cpp',
      uri_base: 'http://10.0.0.11:8989',
      model_match: 'qwen4',
      lora: [{ id: 0, scale: 1.0 }],
      request_params: { think: 'low', keep_alive: -1, options: { num_ctx: 32768, temperature: 1.0 } }
    ]
  end
  let(:conn) { instance_double(Faraday::Connection) }
  let(:props_body) { { 'slot_n_ctx' => 49_152, 'modalities' => { 'vision' => true } }.to_json }
  let(:models_body) { { 'data' => [{ 'id' => model_name }] }.to_json }
  let(:backend) { described_class.new }

  before do
    allow(LocalInferenceApi).to receive_messages(config:, connection: conn)
    allow(conn).to receive(:get) do |path|
      body = { 'props' => props_body, 'v1/models' => models_body }.fetch(path)
      instance_double(Faraday::Response, body:)
    end
  end

  describe '#probe_model' do
    it 'returns the matching served model, with vision capability from /props' do
      expect(backend.probe_model).to eq('id' => model_name, 'name' => model_name, 'capabilities' => ['vision'])
    end

    it 'reports no vision when /props says so' do
      allow(conn).to receive(:get).with('props') {
        instance_double(Faraday::Response, body: { 'modalities' => { 'vision' => false } }.to_json)
      }

      expect(backend.probe_model['capabilities']).to eq []
    end

    it 'returns nil when no served model matches' do
      allow(conn).to receive(:get).with('v1/models') {
        instance_double(Faraday::Response, body: { 'data' => [{ 'id' => 'other-model' }] }.to_json)
      }

      expect(backend.probe_model).to be_nil
    end

    it 'returns nil when the server is unreachable or answers junk' do
      allow(conn).to receive(:get).and_raise Faraday::ConnectionFailed
      expect(backend.probe_model).to be_nil

      allow(conn).to receive(:get) { instance_double(Faraday::Response, body: '<html>nope</html>') }
      expect(backend.probe_model).to be_nil
    end
  end

  describe '#loaded_model' do
    it "reports the model as always loaded, with the server's context length" do
      expect(backend.loaded_model(model_name)).to eq('name' => model_name, 'context_length' => 49_152)
    end

    it 'returns nil for models it does not serve' do
      expect(backend.loaded_model('some-ollama-model:7b')).to be_nil
    end

    it 'returns nil when the server is unreachable' do
      allow(conn).to receive(:get).and_raise Faraday::TimeoutError

      expect(backend.loaded_model(model_name)).to be_nil
    end
  end

  # The facade (LocalInferenceApi.available_model) keys off the probe's 'name', which llama.cpp's
  # /v1/models doesn't have ('id') -- a mapping match_served_model has to get right
  describe 'through LocalInferenceApi' do
    around do |example|
      LocalInferenceApi.reset!
      example.run
      LocalInferenceApi.reset!
    end

    it 'makes the served model available to callers' do
      expect(LocalInferenceApi.available_model).to eq model_name
      expect(LocalInferenceApi.vision?).to be true
    end
  end

  describe '#run_chat_completion' do
    let(:messages) { [{ role: 'system', content: 'sys' }, { role: 'user', content: 'hi' }] }
    let(:posted) { {} }
    # Server-sent events; network chunks don't line up with lines or with [DONE]. Single-quoted:
    # the \n inside JSON strings are literal backslash-n escapes, real newlines end SSE lines
    let(:chunks) do
      [
        'data: {"choices":[{"index":0,"delta":{"content":" lol"}}]}

data: {"choices":[{"index":0,"delta":{"content":"\nno "}}]}

',
        'data: {"choices":[{"index":0,"delta":{}},{"index":0,"finish_reason":"stop"}],' \
        '"usage":{"prompt_tokens":3500,"completion_tokens":2,"total_tokens":3502,' \
        '"prompt_tokens_details":{"cached_tokens":500}},' \
        '"timings":{"cache_n":500,"prompt_n":3000,"prompt_ms":10000}}

data: [DONE]

'
      ]
    end

    before do
      allow(conn).to receive(:post) do |path, body, &block|
        posted.merge!(path:, body: JSON.parse(body, symbolize_names: true))
        req = Struct.new(:options).new(Faraday::RequestOptions.new)
        block.call(req)
        chunks.each { |chunk| req.options.on_data.call(chunk, chunk.bytesize) }
      end
    end

    def run(model_params: {}, request_params: {})
      backend.run_chat_completion(model: model_name, messages:, model_params:, request_params:)
    end

    it 'joins streamed content (lines split across chunks), and strips it' do
      expect(run).to eq "lol\nno"
      expect(posted[:path]).to eq 'v1/chat/completions'
    end

    it 'ignores the blank lines between SSE frames (and after [DONE])' do
      chunk = { choices: [{ delta: { content: 'hi' } }] }.to_json
      chunks.replace(["data: #{chunk}\n\ndata: [DONE]\n\n"])

      expect(run).to eq 'hi'
    end

    it 'sends a streaming request with usage reporting and the configured LoRA adapters' do
      run

      expect(posted[:body]).to include(
        model: model_name,
        messages:,
        stream: true,
        stream_options: { include_usage: true },
        lora: [{ id: 0, scale: 1.0 }]
      )
    end

    it 'translates Ollama-style params: think to reasoning_effort, and drops what llama.cpp lacks' do
      run

      expect(posted[:body]).to include(reasoning_effort: 'low', temperature: 1.0)
      expect(posted[:body]).not_to include(:think, :options, :keep_alive)
    end

    it 'turns think: false into no thinking, and num_predict into max_tokens' do
      run(model_params: { num_predict: 200 }, request_params: { think: false })

      expect(posted[:body]).to include(reasoning_effort: 'none', max_tokens: 200)
    end

    it 'omits lora entirely when not configured' do
      config.lora = nil
      run

      expect(posted[:body]).not_to include(:lora)
    end

    it 'turns message images into OpenAI content parts' do
      messages << { role: 'user', content: 'what is this?', images: ['aGVsbG8='] }
      run

      expect(posted[:body][:messages].last).to eq(
        role: 'user', content: [
          { type: 'text', text: 'what is this?' },
          { type: 'image_url', image_url: { url: 'data:image/jpeg;base64,aGVsbG8=' } }
        ]
      )
    end

    it 'yields each piece of output content, and reasoning as thinking' do
      chunks.unshift(%(data: {"choices":[{"index":0,"delta":{"reasoning_content":"hmm"}}]}\n\n))

      yielded = []
      output = backend.run_chat_completion(model: model_name, messages:, model_params: {}) { |*piece| yielded << piece }

      expect(yielded).to eq [['hmm', :thinking], [' lol', :content], ["\nno ", :content]]
      expect(output).to eq "lol\nno"
    end

    it 'raises ResponseError (a Faraday::Error) on structured errors' do
      chunks.replace([%(data: {"error":{"code":500,"message":"exceeds the available context size"}}\n\n)])

      expect { run }.to raise_error(LocalInferenceApi::ResponseError, /available context size/) { |e|
        expect(e).to be_a Faraday::Error
      }
    end

    it 'raises ResponseError for malformed data lines' do
      chunks.replace(["data: <html>502 bad gateway</html>\n\n"])

      expect { run }.to raise_error(LocalInferenceApi::ResponseError, /Unexpected response/)
    end

    it 'lets HTTP errors through' do
      allow(conn).to receive(:post).and_raise Faraday::ResourceNotFound

      expect { run }.to raise_error Faraday::ResourceNotFound
    end

    describe 'prompt speed (for ETAs)' do
      def timings_chunk(prompt_n:, prompt_ms:)
        %(data: {"timings":{"cache_n":500,"prompt_n":#{prompt_n},"prompt_ms":#{prompt_ms}}}\n\n)
      end

      it 'records uncached prompt tokens per second from final timings' do
        chunks.replace([timings_chunk(prompt_n: 3000, prompt_ms: 10_000)])
        run

        expect(LocalInferenceApi.prompt_tokens_per_second).to eq 300.0
      end

      it 'ignores requests with too few uncached prompt tokens' do
        chunks.replace([timings_chunk(prompt_n: 100, prompt_ms: 50)])
        run

        expect(LocalInferenceApi.prompt_tokens_per_second).to be_nil
      end
    end
  end
end

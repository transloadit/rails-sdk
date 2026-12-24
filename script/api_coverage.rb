# Shows which public API operations this SDK cannot call yet, and fails when that changes
# without an update of script/api_coverage.baseline.
#
#   bundle exec ruby script/api_coverage.rb            # check
#   bundle exec ruby script/api_coverage.rb --update   # accept the current result
#
# This gem sends no requests itself: Transloadit::Rails::Engine hands out clients of the
# `transloadit` gem. The check therefore covers both gems, with the installed `transloadit`.
# Set TRANSLOADIT_OPENAPI to a local copy of the API document to skip the download.

require "faraday"
require "json"
require "open-uri"
require "socket"
require "stringio"
require "timeout"
require "transloadit-rails"
require "rails/generators"

module ApiCoverage
  DOCUMENT_URL = "https://api2.transloadit.com/openapi.json"
  BASELINE = File.expand_path("api_coverage.baseline", __dir__)
  COMMAND = "bundle exec ruby script/api_coverage.rb --update"
  HTTP_METHODS = %w[get put post delete options head patch trace]
  API_HOST = "api2.transloadit.com"
  STATUS = {
    ok: "ASSEMBLY_COMPLETED", assembly_id: "sample-id",
    assembly_ssl_url: "https://#{API_HOST}/assemblies/sample-id"
  }

  # Public methods that send no request, by reason. List every method by name, so that
  # a new one always needs a decision.
  SENDS_NO_REQUEST = {
    "returns or changes local configuration" => %w[
      Transloadit#key Transloadit#key= Transloadit#secret Transloadit#secret=
      Transloadit#duration Transloadit#duration= Transloadit#max_size Transloadit#max_size=
      Transloadit::ApiModel#options Transloadit::ApiModel#options= Transloadit::ApiModel#transloadit
      Transloadit::Rails::Engine.application Transloadit::Rails::Engine.application=
      Transloadit::Rails::Engine.configuration
      Transloadit::Request#url Transloadit::Request#secret Transloadit::Request#secret=
      Transloadit::Request.trusted_hosts Transloadit::Request.trusted_hosts=
      Transloadit::Request.reset_trusted_hosts!
      Transloadit::Response::Assembly#transloadit Transloadit::Response::Assembly#transloadit=
      Transloadit::Step#name Transloadit::Step#name= Transloadit::Step#robot
      Transloadit::Step#options Transloadit::Step#options=
    ],
    "builds an object whose own methods are checked here" => %w[
      Transloadit#assembly Transloadit#step Transloadit#template
      Transloadit::Rails::Engine.template Transloadit::Rails::Engine.transloadit
    ],
    "converts, signs, validates or parses values locally" => %w[
      Transloadit#inspect Transloadit#to_hash Transloadit#to_json
      Transloadit#signed_assembly_params Transloadit#signed_smart_cdn_url Transloadit#verify_notification!
      Transloadit::ApiModel#inspect Transloadit::ApiModel#to_hash Transloadit::ApiModel#to_json
      Transloadit::Assembly#steps Transloadit::Assembly#to_hash
      Transloadit::JsonParser.load
      Transloadit::Rails::Engine.sign
      Transloadit::Request#inspect Transloadit::Request._hmac Transloadit::Request.trusted_host?
      Transloadit::Request.validate_absolute_url Transloadit::Request.validate_url
      Transloadit::Step#inspect Transloadit::Step#to_hash Transloadit::Step#to_json Transloadit::Step#use
    ],
    "reads or replaces a response that was already received" => %w[
      Transloadit::Response#[] Transloadit::Response#body Transloadit::Response#code
      Transloadit::Response#extend! Transloadit::Response#headers Transloadit::Response#inspect
      Transloadit::Response#replace Transloadit::Response#status
      Transloadit::Response::Assembly#aborted? Transloadit::Response::Assembly#assembly_ssl_url
      Transloadit::Response::Assembly#canceled? Transloadit::Response::Assembly#completed?
      Transloadit::Response::Assembly#error? Transloadit::Response::Assembly#executing?
      Transloadit::Response::Assembly#finished? Transloadit::Response::Assembly#rate_limit?
      Transloadit::Response::Assembly#replace Transloadit::Response::Assembly#replaying?
      Transloadit::Response::Assembly#status_rate_limit? Transloadit::Response::Assembly#uploading?
      Transloadit::Response::Assembly#wait_time
    ],
    "handles a request or renders a page inside the Rails application" => %w[
      Transloadit::Generators::InstallGenerator#copy_configuration
      Transloadit::RSpec::RequestSpecHelper#stub_transloadit!
      Transloadit::Rails::NotificationVerifier#transloadit_notification
      Transloadit::Rails::NotificationVerifier#transloadit_notification_client
      Transloadit::Rails::NotificationVerifier#verify_transloadit_notification
      Transloadit::Rails::ParamsDecoder#decode_transloadit_json Transloadit::Rails::ParamsDecoder#transloadit?
      Transloadit::Rails::ParamsDecoder#transloadit_params
      Transloadit::Rails::ViewHelper#transloadit Transloadit::Rails::ViewHelper#transloadit_jquerify
    ],
    "has no path of its own: the low-level transport sends to the path its caller passes" => %w[
      Transloadit::Request#get Transloadit::Request#delete Transloadit::Request#post Transloadit::Request#put
    ]
  }

  # One call for every other public method. The recorder answers with STATUS.
  SAMPLES = {
    "Transloadit#bill" => -> { client.bill(1, 2026) },
    "Transloadit::Assembly#create!" => -> { Transloadit::Rails::Engine.template(:sample).create!(StringIO.new("x")) },
    "Transloadit::Assembly#submit!" => -> { client.assembly.submit!(StringIO.new("x")) },
    "Transloadit::Assembly#list" => -> { client.assembly.list },
    "Transloadit::Assembly#get" => -> { client.assembly.get("sample-id") },
    "Transloadit::Assembly#replay" => -> { client.assembly.replay("sample-id") },
    "Transloadit::Assembly#get_notifications" => -> { client.assembly.get_notifications },
    "Transloadit::Assembly#replay_notification" => -> { client.assembly.replay_notification("sample-id") },
    "Transloadit::Response::Assembly#reload!" => -> { status.reload! },
    "Transloadit::Response::Assembly#cancel!" => -> { status.cancel! },
    "Transloadit::Response::Assembly#reload_until_finished!" =>
      -> { status(ok: "ASSEMBLY_EXECUTING").reload_until_finished!(interval: 0.01) },
    "Transloadit::Template#create" => -> { client.template.create(name: "sample", template: {steps: {}}) },
    "Transloadit::Template#list" => -> { client.template.list },
    "Transloadit::Template#get" => -> { client.template.get("sample-id") },
    "Transloadit::Template#update" => -> { client.template.update("sample-id", name: "sample") },
    "Transloadit::Template#delete" => -> { client.template.delete("sample-id") }
  }

  # Replaces the HTTP client, so requests are recorded as sent but never leave the process.
  class Recorder < Faraday::Adapter
    REQUESTS = []

    def call(env)
      super
      path = env.url.path
      path = "//#{env.url.host}#{path}" unless env.url.host == API_HOST
      REQUESTS << [env.method.to_s.upcase, path]
      save_response(env, 200, JSON.generate(STATUS))
      @app.call(env)
    end
  end

  module_function

  def client
    Transloadit::Rails::Engine.transloadit
  end

  def status(changes = {})
    Transloadit::Response.new(body: JSON.generate(STATUS.merge(changes)), headers: {}, status: 200)
      .extend!(Transloadit::Response::Assembly).tap { |response| response.transloadit = client }
  end

  def run(update)
    operations = load_operations
    prepare
    methods = public_methods_of(Transloadit)
    recorded, problems = record(methods)
    supported, outside = match(recorded, operations)
    resumable, api = operations.partition { |operation| operation[:path].match?(%r{\A/resumable/files(/|\z)}) }
    lines = ->(word, entries) { entries.map { |entry, names| "#{word} #{entry}: #{names.sort.join(", ")}" }.sort }
    by_id = ->(group) { supported.slice(*group).transform_keys { |operation| operation[:id] } }
    result = [
      "# Generated by: #{COMMAND}",
      "# Supported API operations", *lines.call("supported", by_id.call(api)),
      "# Missing API operations", *(api - supported.keys).map { |operation| "missing #{operation[:id]}" }.sort,
      "# Requests outside the document", *lines.call("outside", outside),
      "# Supported resumable operations (the others do not count as missing)", *lines.call("resumable", by_id.call(resumable))
    ]

    puts result, "", "transloadit #{Transloadit::VERSION}, #{methods.size} public methods"
    puts "Supported: #{(api & supported.keys).size} of #{api.size} API operations"
    puts "Resumable: #{(resumable & supported.keys).size} of #{resumable.size} (neither gem uses a tus library)"

    # A baseline from an incomplete recording would be wrong, so fix other problems first.
    if update && problems.empty?
      File.write(BASELINE, "#{result.join("\n")}\n")
      puts "\nUpdated #{BASELINE}"
    end
    problems += baseline_problems(result) unless update
    return if problems.empty?

    abort "\nAPI coverage check failed:\n#{problems.map { |problem| "  - #{problem}" }.join("\n")}"
  end

  def load_operations
    file = ENV["TRANSLOADIT_OPENAPI"].to_s
    document = JSON.parse(
      file.empty? ? Timeout.timeout(30) { URI.parse(DOCUMENT_URL).read } : File.read(file, encoding: "UTF-8")
    )
    document.fetch("paths").flat_map do |path, item|
      abort "Unsupported $ref as the path item of #{path}" if item.key?("$ref")
      abort "Unsupported path segment with text and a parameter in #{path}" if path.match?(%r{[^/]\{|\}[^/]})

      item.slice(*HTTP_METHODS).map do |verb, operation|
        {id: operation.fetch("operationId"), verb: verb.upcase, path: path}
      end
    end
  end

  # Loads every file of both gems and makes real connections impossible.
  def prepare
    Object.const_set(:RSpec, Module.new { define_singleton_method(:configure) {} }) unless defined?(::RSpec)
    [File.expand_path("../lib", __dir__), "#{Gem.loaded_specs.fetch("transloadit").full_gem_path}/lib"].each do |lib|
      Dir.glob("**/*.rb", base: lib).sort.each { |file| require file }
    end
    [[TCPSocket, :open], [TCPSocket, :new], [Socket, :tcp]].each do |target, name|
      target.define_singleton_method(name) { |*| raise "The API coverage check must not use the network" }
    end
    Faraday::Adapter.register_middleware(api_coverage: Recorder)
    Faraday.default_adapter = :api_coverage
    Rails.env = "test"
    Transloadit::Rails::Engine.instance_variable_set(:@configuration, {
      "auth" => {"key" => "sample-key", "secret" => "sample-secret", "duration" => 1800},
      "templates" => {"sample" => "sample-id"}
    })
  end

  # Walks all public constants. Exceptions only carry data, so they are left out.
  def public_methods_of(mod, seen = [])
    return [] if seen.include?(mod) || (mod.is_a?(Class) && mod <= Exception)

    seen << mod
    # An autoload that is still pending after prepare points to a file that does not exist.
    nested = mod.constants(false).reject { |name| mod.autoload?(name) }.map { |name| mod.const_get(name) }
    nested = nested.select { |value| value.is_a?(Module) && value.name.to_s.start_with?("#{mod.name}::") }
    mod.public_instance_methods(false).map { |name| "#{mod.name}##{name}" } +
      mod.singleton_class.public_instance_methods(false).map { |name| "#{mod.name}.#{name}" } +
      nested.flat_map { |value| public_methods_of(value, seen) }
  end

  def record(methods)
    exempt = SENDS_NO_REQUEST.values.flatten
    problems = (methods - exempt - SAMPLES.keys).map { |name| "#{name} needs a call in SAMPLES or an entry in SENDS_NO_REQUEST" }
    problems += ((exempt + SAMPLES.keys) - methods).map { |name| "#{name} is listed but is not a public method" }
    problems += (exempt & SAMPLES.keys).map { |name| "#{name} is in both SAMPLES and SENDS_NO_REQUEST" }
    recorded = SAMPLES.slice(*methods).flat_map do |name, sample|
      Recorder::REQUESTS.clear
      called = []
      begin
        trace = TracePoint.new(:call) do |call|
          called << (call.self.is_a?(Module) ? "#{call.self}.#{call.callee_id}" : "#{call.defined_class}##{call.callee_id}")
        end
        silence_warnings { trace.enable { Timeout.timeout(5) { sample.call } } }
        problems << "The sample for #{name} does not call it" unless called.include?(name)
        problems << "The sample for #{name} sent no request" if Recorder::REQUESTS.empty?
      rescue => error
        problems << "The sample for #{name} raised #{error.class}: #{error.message}"
      end
      Recorder::REQUESTS.uniq.map { |request| [name, *request] }
    end
    [recorded, problems]
  end

  def match(recorded, operations)
    supported = Hash.new { |hash, key| hash[key] = [] }
    outside = Hash.new { |hash, key| hash[key] = [] }
    # Fewest parameters first, so a literal path wins over a template.
    paths = operations.map { |operation| operation[:path] }.uniq.sort_by { |path| path.count("{") }
    recorded.each do |name, verb, sent|
      path = paths.find { |candidate| sent.match?(/\A#{Regexp.escape(candidate).gsub(/\\\{.*?\\\}/, "[^/]+")}\z/) }
      operation = operations.find { |candidate| candidate[:path] == path && candidate[:verb] == verb }
      (operation ? supported[operation] : outside["#{verb} #{sent}"]) << name
    end
    [supported, outside]
  end

  def baseline_problems(result)
    lines = File.exist?(BASELINE) ? File.readlines(BASELINE, chomp: true, encoding: "UTF-8") : []
    problems = (result - lines).map { |line| "add this line to #{File.basename(BASELINE)}: #{line}" } +
      (lines - result).map { |line| "remove this line from #{File.basename(BASELINE)}: #{line}" }
    problems << "#{File.basename(BASELINE)} is not sorted or repeats a line" if problems.empty? && lines != result
    problems << "or accept all baseline changes with: #{COMMAND}" if problems.any?
    problems
  end
end

ApiCoverage.run(ARGV.include?("--update"))

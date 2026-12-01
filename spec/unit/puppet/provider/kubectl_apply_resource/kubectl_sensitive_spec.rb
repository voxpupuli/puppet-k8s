# frozen_string_literal: true

require 'spec_helper'
require 'base64'

# Runs whole resources through Puppet's transaction with the client replaced by Puppet's own execution stub.
# The stub sees the real argument list and options, and the files named in the arguments while the call runs.
# A planted marker stands for the secret: it must appear in the files sent to the client and nowhere else.
RSpec.describe Puppet::Type.type(:kubectl_apply).provider(:kubectl) do
  describe 'applying through a stubbed client' do
    def sensitive_class
      Puppet::Pops::Types::PSensitiveType::Sensitive
    end

    def deferred_class
      Puppet::Pops::Evaluator::DeferredValue
    end

    def marker
      'planted-secret-marker-7d41'
    end

    def encoded_marker
      Base64.strict_encode64(marker)
    end

    def kubectl_path
      '/usr/local/bin/kubectl'
    end

    def name
      'app-credentials'
    end

    def failure_prefix
      "change from 'absent' to 'present' failed: "
    end

    def unwrapped_warning
      'Content of a Secret is not wrapped in Sensitive, so the catalog and PuppetDB hold its values in clear; wrap the values'
    end

    let(:content) do
      {
        'type' => 'Opaque',
        'data' => { 'password' => sensitive_class.new(encoded_marker), 'user' => 'YWRtaW4=' },
      }
    end

    let(:resource_properties) do
      {
        ensure: :present,
        name: name,
        namespace: 'apps',
        api_version: 'v1',
        kind: 'Secret',
        content: content,
      }
    end

    let(:live_object)     { nil }
    let(:client_behavior) { {} }
    let(:calls)           { [] }
    let(:logs)            { [] }

    let(:resource) { Puppet::Type::Kubectl_apply.new(resource_properties) }
    let(:report)   { apply_resource }

    def live_secret(data)
      {
        'apiVersion' => 'v1',
        'kind' => 'Secret',
        'metadata' => { 'name' => name, 'namespace' => 'apps', 'uid' => 'f19909a0', 'resourceVersion' => '7' },
        'type' => 'Opaque',
        'data' => data,
      }
    end

    def files_named_in(command)
      paths = command.select { |arg| arg.start_with?(Dir.tmpdir) && File.file?(arg) }
      paths.to_h { |path| [path, { content: File.read(path), mode: File.stat(path).mode & 0o777 }] }
    end

    # A read arrives wrapped in the shell's stderr redirection: ['/bin/sh', '-c', script, <stderr file>, client, ...].
    def answer_client(command, options)
      redirected  = command.first == '/bin/sh'
      stderr_path = redirected ? command[3] : nil
      argv        = redirected ? command.drop(4) : command
      verb        = argv.find { |arg| %w[get create patch delete].include?(arg) }
      status      = (verb == client_behavior[:failing_verb]) ? 1 : 0
      output      = if status != 0 then "client error: #{marker}"
                    elsif verb == 'get' then client_behavior.fetch(:get_output) { live_object ? live_object.to_json : '' }
                    else ''
                    end
      calls << { verb: verb, argv: argv, command: command, options: options, files: files_named_in(command).except(stderr_path) }

      File.write(stderr_path, client_behavior.fetch(:error_text, "The connection to the server localhost:8080 was refused\n")) if stderr_path && status != 0
      raise Puppet::ExecutionFailure, "Execution of '#{argv.join(' ')}' returned #{status}: #{output}" if options[:failonfail] && status != 0

      Puppet::Util::Execution::ProcessOutput.new(output, status)
    end

    def apply_resource
      catalog = Puppet::Resource::Catalog.new
      catalog.add_resource(resource)
      catalog.apply.report
    end

    def event_messages(report)
      report.resource_statuses.values.flat_map { |status| status.events.map(&:message) }
    end

    def call_for(verb)
      calls.find { |call| call[:verb] == verb }
    end

    def verbs
      calls.map { |call| call[:verb] }
    end

    # The warning setting is read when the resource is built, so it is set around the whole example.
    def with_warn_setting(value)
      previous = ENV.fetch('PUPPET_K8S_WARN_UNWRAPPED_SECRETS', nil)
      ENV['PUPPET_K8S_WARN_UNWRAPPED_SECRETS'] = value
      yield
    ensure
      ENV['PUPPET_K8S_WARN_UNWRAPPED_SECRETS'] = previous
    end

    def expect_no_secret_anywhere(report)
      everything = [
        calls.map { |call| call[:command] + [call[:options].inspect] },
        logs.map(&:message),
        report.to_data_hash.to_json,
      ].flatten.join("\n")

      expect(everything).not_to include(marker)
      expect(everything).not_to include(encoded_marker)
    end

    around do |example|
      previous_level = Puppet::Util::Log.level
      collector      = Puppet::Test::LogCollector.new(logs)
      Puppet::Util::Log.level = :debug
      Puppet::Util::Log.newdestination(collector)

      example.run
    ensure
      Puppet::Util::ExecutionStub.reset
      Puppet::Util::Log.close(collector)
      Puppet::Util::Log.level = previous_level
    end

    before do
      provider = described_class.new(resource)
      resource.provider = provider
      allow(described_class).to receive(:suitable?).and_return(true)
      allow(provider).to receive(:command).with(:kubectl).and_return(kubectl_path)
      allow(Puppet::Util).to receive(:which).and_call_original
      allow(Puppet::Util).to receive(:which).with('kubectl').and_return(kubectl_path)
      allow(Puppet::Util::Storage).to receive(:store)

      Puppet::Util::ExecutionStub.set { |command, options, *_io| answer_client(command, options) }
    end

    context 'with a Secret that does not exist yet' do
      it 'reads it with a command that cannot mix errors into the JSON' do
        report
        expect(call_for('get')[:argv]).to eq(
          [kubectl_path, '--namespace', 'apps', 'get', 'Secret', name, '--ignore-not-found', '--output', 'json'],
        )
      end

      it 'creates it from a 0600 file that holds the unwrapped values' do
        report
        create = call_for('create')
        path   = create[:argv].last

        expect(create[:argv]).to eq([kubectl_path, '--namespace', 'apps', 'create', '-f', path])
        expect(create[:files][path][:mode]).to eq(0o600)
        expect(JSON.parse(create[:files][path][:content]).dig('data', 'password')).to eq(encoded_marker)
        expect(create[:files][path][:content]).not_to include('Sensitive [value redacted]')
      end

      it 'removes the file when the call is over' do
        report
        expect(File.exist?(call_for('create')[:argv].last)).to be false
      end

      it 'runs every call as sensitive, without a shell string and without failing on the exit status' do
        report
        expect(calls.map { |call| call[:options].values_at(:sensitive, :failonfail, :combine) }).to all(eq([true, false, false]))
      end

      it 'reports only that it was created' do
        expect(event_messages(report)).to eq(['created Secret apps/app-credentials'])
      end

      it 'leaks the value nowhere' do
        expect_no_secret_anywhere(report)
      end

      it 'marks content as sensitive' do
        expect(resource.parameter(:content).sensitive).to be true
      end

      context 'with show_diff set' do
        let(:resource_properties) { super().merge(show_diff: true) }

        it 'still reports only that it was created' do
          expect(event_messages(report)).to eq(['created Secret apps/app-credentials'])
        end
      end

      context 'in noop mode' do
        let(:resource_properties) { super().merge(noop: true) }

        it 'reports only that it would be created, and writes nothing' do
          expect(event_messages(report)).to eq(['created Secret apps/app-credentials (noop)'])
          expect(verbs).to eq(['get'])
          expect_no_secret_anywhere(report)
        end
      end

      context 'when the client fails' do
        let(:client_behavior) { { failing_verb: 'create' } }

        it 'reports the verb, the object, the exit status and a fixed category, never the client\'s text' do
          expect(event_messages(report)).to eq(
            ["#{failure_prefix}kubectl create Secret apps/app-credentials failed with exit status 1 (the server reported: unable to connect)"],
          )
        end

        {
          'Error from server (AlreadyExists): secrets "x" already exists' => 'already exists',
          'Error from server (NotFound): namespaces "apps" not found' => 'not found',
          'Error from server (Forbidden): secrets is forbidden' => 'forbidden or unauthorized',
          'error: You must be logged in to the server (Unauthorized)' => 'forbidden or unauthorized',
          'Error from server (Conflict): the object has been modified' => 'conflict',
          'Error from server (Invalid): Secret "x" is invalid' => 'invalid',
          'Unable to connect to the server: dial tcp: i/o timeout' => 'unable to connect',
        }.each do |text, category|
          context "when the client says: #{text}" do
            let(:client_behavior) { super().merge(error_text: "#{text}\n{\"data\":{\"password\":\"#{encoded_marker}\"}}\n") }

            it "reports the category #{category} and nothing of the text" do
              expect(event_messages(report).first).to end_with("failed with exit status 1 (the server reported: #{category})")
              expect_no_secret_anywhere(report)
            end
          end
        end

        context 'when the client reports the object as invalid in its own words' do
          let(:client_behavior) do
            super().merge(error_text: "The Secret \"app-credentials\" is invalid: data[bad key]: Invalid value: \"bad key\": a valid config key must consist of alphanumeric characters\n")
          end

          it 'reports the category invalid and never quotes the line' do
            expect(event_messages(report)).to eq(
              ["#{failure_prefix}kubectl create Secret apps/app-credentials failed with exit status 1 (the server reported: invalid)"],
            )
            expect(logs.map(&:message).join("\n")).not_to include('bad key')
          end
        end

        context 'when the invalid line holds a value after "Invalid value:"' do
          let(:client_behavior) do
            super().merge(error_text: "The Secret \"app-credentials\" is invalid: data[password]: Invalid value: \"#{marker}\": must be no more than 1048576 bytes\n")
          end

          it 'reports the category invalid and leaks the value nowhere' do
            expect(event_messages(report).first).to end_with('failed with exit status 1 (the server reported: invalid)')
            expect_no_secret_anywhere(report)
          end
        end

        context 'when quoted object text holds words that look like a category' do
          let(:client_behavior) do
            super().merge(error_text: "Error from server (Conflict): key \"NotFound\" has value \"already exists, forbidden, invalid\"\n{\"data\":{\"not found\":\"#{encoded_marker}\"}}\n")
          end

          it 'takes the category from the server\'s reason token only' do
            expect(event_messages(report).first).to end_with('failed with exit status 1 (the server reported: conflict)')
            expect_no_secret_anywhere(report)
          end
        end

        context 'when no line carries a reason token, only loose words' do
          let(:client_behavior) { super().merge(error_text: "secret not found, forbidden, invalid, conflict, already exists #{marker}\n") }

          it 'reports the exit status only' do
            expect(event_messages(report)).to eq(["#{failure_prefix}kubectl create Secret apps/app-credentials failed with exit status 1"])
          end
        end

        context 'when the client says something no category covers' do
          let(:client_behavior) { super().merge(error_text: "something unusual #{marker}\n") }

          it 'reports the exit status only' do
            expect(event_messages(report)).to eq(["#{failure_prefix}kubectl create Secret apps/app-credentials failed with exit status 1"])
            expect_no_secret_anywhere(report)
          end
        end

        it 'leaks the value, which the client echoed, nowhere' do
          expect_no_secret_anywhere(report)
        end
      end
    end

    context 'with content given the way the compiler hands it over' do
      let(:content) { { 'type' => 'Opaque', 'data' => { 'password' => encoded_marker } } }
      let(:resource) do
        Puppet::Type::Kubectl_apply.new(
          Puppet::Resource.new(
            'kubectl_apply', name,
            parameters: resource_properties.reject { |key, _| key == :name },
            sensitive_parameters: [:content]
          ),
        )
      end

      it 'marks content without a warning' do
        report
        expect(resource.parameter(:content).sensitive).to be true
        expect(logs.map(&:message)).not_to include(a_string_matching(%r{Unable to mark}))
      end

      it 'creates the object and leaks nothing' do
        report
        expect(JSON.parse(call_for('create')[:files].values.first[:content]).dig('data', 'password')).to eq(encoded_marker)
        expect_no_secret_anywhere(report)
      end
    end

    context 'with content that is a Sensitive Hash itself' do
      let(:content) { sensitive_class.new({ 'type' => 'Opaque', 'data' => { 'password' => encoded_marker } }) }

      it 'sends the unwrapped values and leaks nothing' do
        report
        expect(JSON.parse(call_for('create')[:files].values.first[:content]).dig('data', 'password')).to eq(encoded_marker)
        expect_no_secret_anywhere(report)
      end
    end

    context 'with a Secret that is already identical' do
      let(:live_object) { live_secret('password' => encoded_marker, 'user' => 'YWRtaW4=') }

      it 'changes nothing and makes no write' do
        expect(report.resource_statuses.values.first.changed).to be false
        expect(verbs).to eq(['get'])
        expect(event_messages(report)).to eq([])
      end

      it 'leaks the value nowhere' do
        expect_no_secret_anywhere(report)
      end
    end

    context 'with a Secret whose value differs' do
      let(:live_object) { live_secret('password' => Base64.strict_encode64('something else'), 'user' => 'YWRtaW4=') }

      it 'patches with the difference from a 0600 file, never from an argument' do
        report
        patch = call_for('patch')
        path  = patch[:argv].last

        expect(patch[:argv]).to eq(
          [kubectl_path, '--namespace', 'apps', 'patch', 'Secret', name, '--type', 'merge', '--patch-file', path],
        )
        expect(patch[:argv]).not_to include('-p')
        expect(patch[:files].keys).to eq([path])
        expect(patch[:files][path][:mode]).to eq(0o600)
        expect(JSON.parse(patch[:files][path][:content])).to eq('data' => { 'password' => encoded_marker })
        expect(verbs).to eq(%w[get patch])
      end

      it 'reports only that it was updated, whatever show_diff says' do
        expect(event_messages(report)).to eq(['updated Secret apps/app-credentials'])
      end

      it 'reports the same in noop mode and writes nothing' do
        resource[:noop] = true
        expect(event_messages(report)).to eq(['updated Secret apps/app-credentials (noop)'])
        expect(verbs).to eq(['get'])
      end

      it 'leaks the value nowhere' do
        expect_no_secret_anywhere(report)
      end

      context 'with show_diff set' do
        let(:resource_properties) { super().merge(show_diff: true) }

        it 'still reports only that it was updated' do
          expect(event_messages(report)).to eq(['updated Secret apps/app-credentials'])
        end
      end

      context 'when the client fails' do
        let(:client_behavior) { { failing_verb: 'patch' } }

        it 'reports the verb, the object and the exit status only' do
          expect(event_messages(report)).to eq(["#{failure_prefix}kubectl patch Secret apps/app-credentials failed with exit status 1 (the server reported: unable to connect)"])
          expect_no_secret_anywhere(report)
        end

        context 'when the client reports the object as invalid in its own words, quoting a value' do
          let(:client_behavior) do
            super().merge(error_text: "The Secret \"app-credentials\" is invalid: data[password]: Invalid value: \"#{marker}\": must be no more than 1048576 bytes\n")
          end

          it 'reports the category invalid and leaks the value nowhere' do
            expect(event_messages(report)).to eq(
              ["#{failure_prefix}kubectl patch Secret apps/app-credentials failed with exit status 1 (the server reported: invalid)"],
            )
            expect_no_secret_anywhere(report)
          end
        end
      end

      context 'with update set to false' do
        let(:resource_properties) { super().merge(update: false) }

        it 'leaves the object alone' do
          expect(event_messages(report)).to eq([])
          expect(verbs).to eq(['get'])
        end
      end

      context 'with recreate set' do
        let(:resource_properties) { super().merge(recreate: true) }

        it 'deletes and creates from the same 0600 file' do
          report
          path = call_for('delete')[:argv][-3]

          expect(call_for('delete')[:argv]).to eq([kubectl_path, '--namespace', 'apps', 'delete', '-f', path, '--cascade=orphan', '--wait=false'])
          expect(call_for('create')[:argv]).to eq([kubectl_path, '--namespace', 'apps', 'create', '-f', path])
          expect(call_for('create')[:files][path][:mode]).to eq(0o600)
          expect(verbs).to eq(%w[get delete create])
          expect(event_messages(report)).to eq(['updated Secret apps/app-credentials'])
          expect_no_secret_anywhere(report)
        end

        context 'when deleting from the object file fails' do
          let(:client_behavior) do
            { failing_verb: 'delete', error_text: "The connection to the server localhost:8080 was refused\n{\"data\":\"#{encoded_marker}\"}\n" }
          end

          it 'treats it as a write: a category, none of the client\'s text' do
            expect(event_messages(report).first).to end_with('failed with exit status 1 (the server reported: unable to connect)')
            expect(event_messages(report).first).not_to include('localhost')
            expect_no_secret_anywhere(report)
          end
        end
      end
    end

    context 'with a Secret that should be absent' do
      let(:live_object) { live_secret('password' => encoded_marker) }
      let(:resource_properties) { super().merge(ensure: :absent) }

      it 'deletes it by name' do
        expect(event_messages(report)).to eq(['removed Secret apps/app-credentials'])
        expect(call_for('delete')[:argv]).to eq([kubectl_path, '--namespace', 'apps', 'delete', 'Secret', name])
        expect_no_secret_anywhere(report)
      end

      it 'sends the client\'s stderr to a file of its own, not to the output' do
        report
        expect(call_for('delete')[:command].first(3)).to eq(['/bin/sh', '-c', 'exec "$@" 2>"$0"'])
        expect(call_for('delete')[:options][:combine]).to be false
      end

      context 'with content that holds a Deferred value that cannot be resolved' do
        let(:content) { { 'data' => { 'password' => deferred_class.new(proc { raise "lookup failed for #{marker}" }) } } }

        it 'still removes it, because removing needs no content' do
          expect(event_messages(report)).to eq(['removed Secret apps/app-credentials'])
        end
      end

      context 'when the client fails' do
        let(:client_behavior) { { failing_verb: 'delete' } }

        it 'reports the client\'s error text, but not its output' do
          expect(event_messages(report).first).to end_with('failed with exit status 1: The connection to the server localhost:8080 was refused')
          expect_no_secret_anywhere(report)
        end
      end
    end

    context 'when the client cannot read the Secret' do
      let(:client_behavior) { { failing_verb: 'get' } }

      it 'reports the verb, the object, the exit status and the client\'s error text' do
        report
        expect(logs.map(&:message)).to include(
          'Could not evaluate: kubectl get Secret apps/app-credentials failed with exit status 1: The connection to the server localhost:8080 was refused',
        )
      end

      it 'leaks the value, which the client printed on its output, nowhere' do
        expect_no_secret_anywhere(report)
      end

      context 'when the client\'s stderr holds bytes that are not UTF-8' do
        let(:client_behavior) { super().merge(error_text: "\xFF\xFE binary\nError from server (Forbidden): secrets is forbidden \xFF\n".b) }

        it 'reports a valid string' do
          report
          message = logs.map(&:message).find { |text| text.include?('Error from server (Forbidden)') }

          expect(message).to be_valid_encoding
          expect(message).to end_with("is forbidden \u{FFFD}")
        end
      end

      context 'when a kept line quotes a response body' do
        let(:client_behavior) do
          super().merge(error_text: "Error from server (InternalError): an error on the server (\"#{marker} #{encoded_marker}\") has prevented the request from succeeding\n")
        end

        it 'cuts the line where the quote starts' do
          report
          expect(logs.map(&:message)).to include(
            'Could not evaluate: kubectl get Secret apps/app-credentials failed with exit status 1: Error from server (InternalError): an error on the server',
          )
          expect_no_secret_anywhere(report)
        end
      end

      context 'when the client\'s stderr holds other lines too' do
        let(:client_behavior) do
          super().merge(error_text: "{\"data\":{\"password\":\"#{encoded_marker}\"}}\nError from server (Forbidden): secrets \"app-credentials\" is forbidden\nbody #{marker}\n")
        end

        it 'reports only the lines that start like the client\'s own error reports' do
          report
          expect(logs.map(&:message)).to include(
            'Could not evaluate: kubectl get Secret apps/app-credentials failed with exit status 1: Error from server (Forbidden): secrets "app-credentials" is forbidden',
          )
          expect_no_secret_anywhere(report)
        end
      end
    end

    context 'with a Secret that is not wrapped in Sensitive' do
      let(:content)     { { 'type' => 'Opaque', 'data' => { 'password' => encoded_marker } } }
      let(:live_object) { live_secret('password' => Base64.strict_encode64('old')) }
      let(:resource_properties) { super().merge(show_diff: true) }

      def warnings
        logs.select { |log| log.level == :warning }.map(&:message)
      end

      context 'when PUPPET_K8S_WARN_UNWRAPPED_SECRETS is not set (the default)' do
        around { |example| with_warn_setting(nil) { example.run } }

        it 'behaves as before: merge patch from an argument and the shown difference' do
          report
          patch = call_for('patch')

          expect(patch[:argv]).to eq(
            [kubectl_path, '--namespace', 'apps', 'patch', '-f', patch[:argv][5], '-p', %({"data":{"password":"#{encoded_marker}"}}), '--type', 'merge'],
          )
          expect(patch[:options]).to include(failonfail: true, combine: true)
          expect(patch[:options][:sensitive]).to be_falsey
          expect(event_messages(report)).to eq([%(updated Secret apps/app-credentials with {"data"=>{"password"=>"#{encoded_marker}"}})])
        end

        it 'does not warn' do
          report
          expect(warnings).to be_empty
        end
      end

      context 'when PUPPET_K8S_WARN_UNWRAPPED_SECRETS is set to true' do
        around { |example| with_warn_setting('true') { example.run } }

        it 'warns once, naming no value and no key' do
          report
          expect(warnings).to eq([unwrapped_warning])
        end
      end

      context 'when PUPPET_K8S_WARN_UNWRAPPED_SECRETS is set to anything else' do
        around { |example| with_warn_setting('yes') { example.run } }

        it 'does not warn' do
          report
          expect(warnings).to be_empty
        end
      end
    end

    context 'with a wrapped Secret' do
      around { |example| with_warn_setting('true') { example.run } }

      it 'does not warn, also when PUPPET_K8S_WARN_UNWRAPPED_SECRETS is set to true' do
        report
        expect(logs.select { |log| log.level == :warning }).to be_empty
      end
    end

    context 'with show_diff set on a sensitive object' do
      let(:resource_properties) { super().merge(show_diff: true) }

      it 'warns once that the difference is not shown' do
        report
        warnings = logs.select { |log| log.level == :warning }.map(&:message)

        expect(warnings).to eq(['show_diff is ignored: the difference of a sensitive object is never shown'])
      end
    end

    context 'when the live Secret carries a last-applied-configuration annotation' do
      let(:live_object) do
        live_secret('password' => encoded_marker, 'user' => 'YWRtaW4=').tap do |object|
          object['metadata']['annotations'] = { 'kubectl.kubernetes.io/last-applied-configuration' => "{\"data\":{\"password\":\"#{encoded_marker}\"}}" }
        end
      end

      it 'warns without printing the annotation' do
        report
        warnings = logs.select { |log| log.level == :warning }.map(&:message)

        expect(warnings).to eq(['The live object carries a kubectl.kubernetes.io/last-applied-configuration annotation, which holds an earlier copy of its values; remove it'])
        expect_no_secret_anywhere(report)
      end

      context 'and a value changes' do
        let(:live_object) do
          super().tap { |object| object['data']['password'] = Base64.strict_encode64('old value') }
        end

        it 'puts a null for the annotation in the patch, so the earlier copy goes away' do
          report
          patch = call_for('patch')

          expect(JSON.parse(patch[:files][patch[:argv].last][:content])).to eq(
            'data' => { 'password' => encoded_marker },
            'metadata' => { 'annotations' => { 'kubectl.kubernetes.io/last-applied-configuration' => nil } },
          )
        end
      end
    end

    context 'when the client answers with text that is not JSON' do
      let(:client_behavior) { { get_output: "W: not json #{marker}" } }

      it 'reports a fixed message that does not quote the text' do
        report
        expect(logs.map(&:message)).to include(a_string_matching(%r{Could not parse the live Secret apps/app-credentials as JSON}))
        expect_no_secret_anywhere(report)
      end
    end

    context 'with a wrapped Secret written with stringData' do
      let(:content) { { 'type' => 'Opaque', 'stringData' => { 'password' => sensitive_class.new(marker) } } }

      context 'when the Secret does not exist' do
        it 'creates it with the values folded into base64 data' do
          report
          sent = JSON.parse(call_for('create')[:files].values.first[:content])

          expect(sent['data']).to eq('password' => encoded_marker)
          expect(sent).not_to have_key('stringData')
          expect_no_secret_anywhere(report)
        end
      end

      context 'when the server already holds the same value' do
        let(:live_object) { live_secret('password' => encoded_marker) }

        it 'settles: no change on the next run' do
          expect(event_messages(report)).to eq([])
          expect(verbs).to eq(['get'])
        end
      end

      context 'when the server holds another value' do
        let(:live_object) { live_secret('password' => Base64.strict_encode64('old')) }

        it 'patches data only' do
          report
          patch = call_for('patch')

          expect(JSON.parse(patch[:files][patch[:argv].last][:content])).to eq('data' => { 'password' => encoded_marker })
          expect_no_secret_anywhere(report)
        end
      end
    end

    context 'with a nested Deferred value that Puppet left unresolved' do
      let(:content) { { 'type' => 'Opaque', 'data' => { 'password' => deferred_class.new(proc { sensitive_class.new(encoded_marker) }) } } }

      it 'resolves it, sends the value and leaks nothing' do
        report
        sent = call_for('create')[:files].values.first[:content]

        expect(JSON.parse(sent).dig('data', 'password')).to eq(encoded_marker)
        expect(sent).not_to include('DeferredValue')
        expect_no_secret_anywhere(report)
      end

      context 'when the lookup fails with a message holding the value' do
        let(:content) { { 'data' => { 'password' => deferred_class.new(proc { raise "lookup failed for #{marker}" }) } } }

        it 'reports a fixed message and never creates the object' do
          expect(event_messages(report)).to eq(["#{failure_prefix}Could not resolve a Deferred value in content (RuntimeError)"])
          expect(verbs).to eq(['get'])
          expect_no_secret_anywhere(report)
        end
      end
    end

    context 'with a ConfigMap that holds a wrapped value' do
      let(:content)     { { 'data' => { 'setting' => sensitive_class.new('new') } } }
      let(:live_object) { { 'kind' => 'ConfigMap', 'data' => { 'setting' => 'old' } } }
      let(:resource_properties) { super().merge(kind: 'ConfigMap', show_diff: true) }

      it 'is treated as sensitive: patch file, no shown difference' do
        report
        expect(call_for('patch')[:argv]).to include('--patch-file')
        expect(event_messages(report)).to eq(['updated ConfigMap apps/app-credentials'])
      end
    end

    context 'with a ConfigMap that holds nothing wrapped' do
      let(:content)     { { 'data' => { 'setting' => 'new' } } }
      let(:live_object) { { 'kind' => 'ConfigMap', 'data' => { 'setting' => 'old' } } }
      let(:resource_properties) { super().merge(kind: 'ConfigMap', show_diff: true) }

      it 'behaves as before: merge patch from an argument and the shown difference' do
        report
        patch = call_for('patch')

        expect(patch[:argv]).to eq(
          [kubectl_path, '--namespace', 'apps', 'patch', '-f', patch[:argv][5], '-p', '{"data":{"setting":"new"}}', '--type', 'merge'],
        )
        expect(patch[:options]).to include(failonfail: true, combine: true)
        expect(patch[:options][:sensitive]).to be_falsey
        expect(event_messages(report)).to eq(['updated ConfigMap apps/app-credentials with {"data"=>{"setting"=>"new"}}'])
      end

      context 'when the client fails' do
        let(:client_behavior) { { failing_verb: 'patch' } }

        it 'keeps the client output in the message, as before' do
          expect(event_messages(report).first).to match(%r{returned 1: client error})
        end
      end
    end
  end
end

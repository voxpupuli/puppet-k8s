# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'

RSpec.describe Puppet::Type.type(:kubectl_apply).provider(:file) do
  let(:sensitive_class) { Puppet::Pops::Types::PSensitiveType::Sensitive }
  let(:dir)             { Dir.mktmpdir('kubectl_apply_file') }
  let(:path)            { File.join(dir, 'object.json') }
  let(:kind)            { 'Secret' }
  let(:content)         { { 'data' => { 'password' => sensitive_class.new('planted-value') } } }

  let(:resource) do
    Puppet::Type::Kubectl_apply.new(name: 'example', namespace: 'apps', api_version: 'v1', kind: kind, content: content, file: path)
  end
  let(:provider) { described_class.new(resource) }

  before { resource.provider = provider }

  after { FileUtils.remove_entry(dir) }

  describe 'a sensitive object' do
    it 'writes the unwrapped values' do
      provider.create

      expect(JSON.parse(File.read(path)).dig('data', 'password')).to eq('planted-value')
    end

    it 'writes the file for its owner only' do
      provider.create

      expect(File.stat(path).mode & 0o777).to eq(0o600)
    end

    it 'narrows the mode of a file that already exists' do
      File.write(path, '{}')
      File.chmod(0o644, path)
      provider.create

      expect(File.stat(path).mode & 0o777).to eq(0o600)
    end

    it 'does not change the content it was given' do
      provider.create

      expect(resource[:content]['data']['password']).to be_a(sensitive_class)
    end

    it 'settles when the file holds the same object' do
      provider.create

      expect(described_class.new(resource).tap { |other| resource.provider = other }.exists?).to be true
    end
  end

  describe 'an object that is not sensitive' do
    let(:kind)    { 'ConfigMap' }
    let(:content) { { 'data' => { 'setting' => 'value' } } }

    it 'is written as before, with the default mode' do
      provider.create

      expect(JSON.parse(File.read(path)).dig('data', 'setting')).to eq('value')
      expect(File.stat(path).mode & 0o777).to eq(0o666 & ~File.umask)
    end
  end

  describe 'removal' do
    let(:resource) do
      Puppet::Type::Kubectl_apply.new(
        ensure: :absent, name: 'example', api_version: 'v1', kind: kind, file: path,
        content: { 'data' => { 'password' => Puppet::Pops::Evaluator::DeferredValue.new(proc { raise 'cannot resolve' }) } }
      )
    end

    it 'needs no content, so an unresolvable Deferred value does not matter' do
      File.write(path, '{}')

      expect { provider.exists? }.not_to raise_error
    end

    it 'deletes the file' do
      File.write(path, '{}')
      provider.destroy

      expect(File.exist?(path)).to be false
    end
  end
end

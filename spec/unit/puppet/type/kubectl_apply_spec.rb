# frozen_string_literal: true

require 'spec_helper'
require 'puppet'

describe Puppet::Type.type(:kubectl_apply) do
  let(:resource) do
    Puppet::Type.type(:kubectl_apply).new(
      name: 'bootstrap-token-example',
      namespace: 'kube-system',

      api_version: 'v1',
      kind: 'Secret',

      content: {
        'token-id': 'id',
        'token-secret': 'secret',
        'usage-bootstrap-authentication': 'true',
      }
    )
  end

  context 'resource defaults' do
    it { expect(resource[:kubeconfig]).to eq nil }
    it { expect(resource[:update]).to eq true }
  end

  %w[
    simplename
    default-token-6mqpl
    metrics-server-7cb45bbfd5-gz4t6
  ].each do |name|
    it 'accepts valid names' do
      expect { resource[:resource_name] = name }.not_to raise_error
    end
  end

  [
    'CamelCasedName',
    'name-with space',
    'snake_cased_name',
    'fqdn.like/name',
  ].each do |name|
    it 'rejects invalid names' do
      expect { resource[:resource_name] = name }.to raise_error(Puppet::ResourceError, %r{Resource name must be valid})
    end
  end

  %w[
    default
    kube-system
    some-ridiculously-long-name-thats-still-inside-of-the-limitations-kubernetes-has
  ].each do |name|
    it 'accepts valid namespaces' do
      expect { resource[:namespace] = name }.not_to raise_error
    end
  end

  [
    'CamelCasedName',
    'name-with space',
    'snake_cased_name',
    'fqdn.like/name',
  ].each do |name|
    it 'rejects invalid namespaces' do
      expect { resource[:namespace] = name }.to raise_error(Puppet::Error, %r{Namespace must be valid})
    end
  end

  it 'rejects too long namespaces' do
    expect { resource[:namespace] = 'x' * 254 }.to raise_error(Puppet::Error, %r{Namespace must be valid})
  end

  it 'verify resource[:kubeconfig] is absolute filepath' do
    expect { resource[:kubeconfig] = 'relative/file' }.to raise_error(Puppet::Error, %r{Kubeconfig path must be fully qualified})
  end

  it 'verify resource[:content] is a hash' do
    expect { resource[:content] = [] }.to raise_error(Puppet::Error, %r{Content must be a valid content hash})
  end

  it 'verify resource[:content] is safe' do
    expect { resource[:content] = { 'apiVersion' => 'v2' } }.to raise_error(Puppet::Error, %r{Can't specify apiVersion or kind in content})
    expect { resource[:content] = { 'kind' => 'something' } }.to raise_error(Puppet::Error, %r{Can't specify apiVersion or kind in content})
  end

  describe 'sensitive content' do
    let(:sensitive_class) { Puppet::Pops::Types::PSensitiveType::Sensitive }

    def build(kind:, content:, sensitive_parameters: [])
      Puppet::Type.type(:kubectl_apply).new(
        Puppet::Resource.new(
          'kubectl_apply', 'example',
          parameters: { api_version: 'v1', kind: kind, content: content },
          sensitive_parameters: sensitive_parameters
        ),
      )
    end

    it 'accepts a Sensitive Hash' do
      expect { resource[:content] = sensitive_class.new({ 'data' => {} }) }.not_to raise_error
    end

    it 'rejects a Sensitive value that is not a Hash, without naming it' do
      expect { resource[:content] = sensitive_class.new('planted-value') }.to raise_error(Puppet::Error, %r{Content must be a valid content hash}) { |e| expect(e.message).not_to include('planted-value') }
    end

    it 'rejects apiVersion in a Sensitive Hash' do
      expect { resource[:content] = sensitive_class.new({ 'apiVersion' => 'v2' }) }.to raise_error(Puppet::Error, %r{Can't specify apiVersion or kind in content})
    end

    it 'marks content listed by the compiler without a warning' do
      type = build(kind: 'ConfigMap', content: { 'data' => { 'k' => 'v' } }, sensitive_parameters: [:content])

      expect(type.parameter(:content).sensitive).to be true
      expect(type.sensitive_content?).to be true
    end

    it 'marks content with a nested Sensitive value' do
      type = build(kind: 'ConfigMap', content: { 'data' => { 'k' => sensitive_class.new('v') } })

      expect(type.parameter(:content).sensitive).to be true
    end

    it 'marks content with a nested unresolved Deferred value' do
      type = build(kind: 'ConfigMap', content: { 'data' => { 'k' => Puppet::Pops::Evaluator::DeferredValue.new(proc { 'v' }) } })

      expect(type.parameter(:content).sensitive).to be true
    end

    it 'leaves a Secret with nothing wrapped alone' do
      type = build(kind: 'Secret', content: { 'data' => { 'k' => 'dg==' } })

      expect(type.sensitive_content?).to be false
      expect(type.parameter(:content).sensitive).to be_falsey
    end

    it 'marks a Secret with a wrapped value' do
      type = build(kind: 'Secret', content: { 'data' => { 'k' => sensitive_class.new('dg==') } })

      expect(type.parameter(:content).sensitive).to be true
    end

    it 'leaves plain content of another kind alone' do
      type = build(kind: 'ConfigMap', content: { 'data' => { 'k' => 'v' } })

      expect(type.sensitive_content?).to be false
      expect(type.parameter(:content).sensitive).to be_falsey
    end

    it 'shows the difference of plain content only when show_diff is set' do
      type = build(kind: 'ConfigMap', content: { 'data' => { 'k' => 'v' } })
      allow(type.provider).to receive(:resource_diff).and_return({ 'data' => { 'k' => 'v' } })

      expect(type.shown_diff).to be_nil

      type[:show_diff] = true
      expect(type.shown_diff).to eq({ 'data' => { 'k' => 'v' } })
    end

    it 'never shows the difference of a wrapped Secret' do
      type = build(kind: 'Secret', content: sensitive_class.new({ 'data' => { 'k' => 'dg==' } }))
      type[:show_diff] = true
      allow(type.provider).to receive(:resource_diff).and_return({ 'data' => { 'k' => 'dg==' } })

      expect(type.shown_diff).to be_nil
    end

    it 'shows the difference of a Secret with nothing wrapped when show_diff is set, as before' do
      type = build(kind: 'Secret', content: { 'data' => { 'k' => 'dg==' } })
      type[:show_diff] = true
      allow(type.provider).to receive(:resource_diff).and_return({ 'data' => { 'k' => 'dg==' } })

      expect(type.shown_diff).to eq({ 'data' => { 'k' => 'dg==' } })
    end
  end

  describe 'file autorequire' do
    let(:file_resource) { Puppet::Type.type(:file).new(name: '/root/.kube/config') }
    let(:kubectl_apply_resource) do
      described_class.new(
        name: 'blah',
        namespace: 'default',
        api_version: 'v1',
        kind: 'ConfigMap',
        kubeconfig: '/root/.kube/config'
      )
    end

    let(:auto_req) do
      catalog = Puppet::Resource::Catalog.new
      catalog.add_resource file_resource
      catalog.add_resource kubectl_apply_resource

      kubectl_apply_resource.autorequire
    end

    it 'creates relationship' do
      expect(auto_req.size).to be 1
    end

    it 'links to file resource' do
      expect(auto_req[0].target).to eql kubectl_apply_resource
    end
  end
end

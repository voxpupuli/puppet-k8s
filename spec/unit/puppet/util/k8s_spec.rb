# frozen_string_literal: true

require 'spec_helper'
require File.expand_path('../../../../lib/puppet/util/k8s', __dir__)

describe Puppet::Util::K8s do
  let(:sensitive_class) { Puppet::Pops::Types::PSensitiveType::Sensitive }
  let(:deferred_class)  { Puppet::Pops::Evaluator::DeferredValue }

  describe '.sensitive?' do
    it { expect(described_class.sensitive?({ 'a' => { 'b' => 'c' } })).to be false }
    it { expect(described_class.sensitive?({ 'a' => [{ 'b' => sensitive_class.new('c') }] })).to be true }
    it { expect(described_class.sensitive?(sensitive_class.new({}))).to be true }
    it { expect(described_class.sensitive?({ 'a' => deferred_class.new(proc { 'c' }) })).to be true }
  end

  describe '.unwrap' do
    it 'returns a copy without wrappers, so the original stays wrapped' do
      original = { 'a' => { 'b' => sensitive_class.new('c') }, 'list' => [sensitive_class.new('d'), 'e'] }

      expect(described_class.unwrap(original)).to eq('a' => { 'b' => 'c' }, 'list' => %w[d e])
      expect(original['a']['b']).to be_a(sensitive_class)
    end

    it 'unwraps a top-level Sensitive Hash' do
      expect(described_class.unwrap(sensitive_class.new({ 'a' => 'b' }))).to eq('a' => 'b')
    end

    it 'resolves a nested Deferred value, also when its result is Sensitive' do
      value = { 'a' => deferred_class.new(proc { sensitive_class.new('c') }) }

      expect(described_class.unwrap(value)).to eq('a' => 'c')
    end

    it 'serializes to JSON without the redaction text' do
      expect(described_class.unwrap({ 'a' => sensitive_class.new('c') }).to_json).to eq('{"a":"c"}')
    end

    it 'names no value when a Deferred value fails' do
      value = { 'a' => deferred_class.new(proc { raise 'planted-value' }) }

      expect { described_class.unwrap(value) }.to raise_error(Puppet::Error, 'Could not resolve a Deferred value in content (RuntimeError)')
    end
  end

  describe '.fold_string_data' do
    it 'folds stringData into base64 data and drops stringData' do
      content = { 'type' => 'Opaque', 'data' => { 'kept' => 'a2VwdA==' }, 'stringData' => { 'new' => 'value' } }

      expect(described_class.fold_string_data(content)).to eq(
        'type' => 'Opaque',
        'data' => { 'kept' => 'a2VwdA==', 'new' => 'dmFsdWU=' },
      )
    end

    it 'lets stringData win over data for the same key, as the API server does' do
      content = { 'data' => { 'k' => 'b2xk' }, 'stringData' => { 'k' => 'new' } }

      expect(described_class.fold_string_data(content)).to eq('data' => { 'k' => 'bmV3' })
    end

    it 'turns a null stringData value into a null data value, which a merge patch deletes' do
      expect(described_class.fold_string_data({ 'stringData' => { 'k' => nil } })).to eq('data' => { 'k' => nil })
    end

    it 'returns content without stringData as it is' do
      content = { 'data' => { 'k' => 'dg==' } }

      expect(described_class.fold_string_data(content)).to eq(content)
    end

    it 'does not change its argument' do
      content = { 'stringData' => { 'k' => 'v' } }
      described_class.fold_string_data(content)

      expect(content).to eq('stringData' => { 'k' => 'v' })
    end

    it 'rejects a stringData that is not a Hash, without naming it' do
      expect { described_class.fold_string_data({ 'stringData' => 'planted-value' }) }.to raise_error(Puppet::Error, 'stringData must be a Hash')
    end
  end
end

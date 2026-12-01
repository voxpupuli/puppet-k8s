# frozen_string_literal: true

require 'spec_helper'
require File.expand_path('../../../../lib/puppet/util/k8s', __dir__)

describe Puppet::Util::K8s do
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

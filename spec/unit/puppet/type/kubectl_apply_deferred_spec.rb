# frozen_string_literal: true

require 'spec_helper'

# Runs the agent's own Deferred resolution (DeferredResolver.resolve_and_replace, as the configurer does) over a
# catalog, in both modes of the preprocess_deferred setting, and asks the resulting resource whether it is sensitive.
describe Puppet::Type.type(:kubectl_apply) do
  let(:environment)    { Puppet::Node::Environment.create(:production, []) }
  let(:deferred_class) { Puppet::Pops::Types::TypeFactory.deferred.implementation_class }
  let(:join)           { deferred_class.new('join', [%w[a b], '-']) }
  let(:new_sensitive)  { deferred_class.new('new', [Puppet::Pops::Types::TypeFactory.sensitive, 'x']) }

  def resolved_resource(content, preprocess, sensitive_parameters: [])
    catalog = Puppet::Resource::Catalog.new('probe', environment)
    catalog.add_resource(
      Puppet::Resource.new(
        'kubectl_apply', 'example',
        parameters: { api_version: 'v1', kind: 'ConfigMap', content: content },
        sensitive_parameters: sensitive_parameters
      ),
    )
    Puppet::Pops::Evaluator::DeferredResolver.resolve_and_replace(nil, catalog, environment, preprocess)
    catalog.to_ral.resource('Kubectl_apply[example]')
  end

  [false, true].each do |preprocess|
    context "with preprocess_deferred #{preprocess ? 'on' : 'off (the default)'}" do
      it 'keeps content marked when a nested Deferred is wrapped in Sensitive' do
        type = resolved_resource({ 'data' => { 'k' => Puppet::Pops::Types::PSensitiveType::Sensitive.new(join) } }, preprocess)

        expect(type.sensitive_content?).to be true
      end

      it 'keeps content marked when a nested Deferred returns a Sensitive value' do
        type = resolved_resource({ 'data' => { 'k' => new_sensitive } }, preprocess)

        expect(type.sensitive_content?).to be true
      end

      it 'keeps content marked when the compiler listed it as sensitive' do
        type = resolved_resource({ 'data' => { 'k' => join } }, preprocess, sensitive_parameters: [:content])

        expect(type.sensitive_content?).to be true
      end
    end
  end

  it 'treats a nested Deferred that returns a plain value as sensitive while it is unresolved' do
    expect(resolved_resource({ 'data' => { 'k' => join } }, false).sensitive_content?).to be true
  end

  it 'cannot tell, once resolved, that a nested Deferred returned a plain value (a ConfigMap stays unmarked)' do
    expect(resolved_resource({ 'data' => { 'k' => join } }, true).sensitive_content?).to be false
  end
end

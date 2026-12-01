# frozen_string_literal: true

require 'puppet/parameter/boolean'
require File.expand_path('../util/k8s', __dir__)

Puppet::Type.newtype(:kubectl_apply) do
  desc <<-DOC
  Example:

  To encode the bootstrap token "tokenid.tokensecret" into a Kubernetes secret;

      $tokenid = 'tokenid'
      $tokensecret = 'tokensecret'
      kubectl_apply { "bootstrap-token-${tokenid}":
        namespace   => 'kube-system',
        kubeconfig  => '/root/.kube/config',

        api_version => 'v1',
        kind        => 'Secret',

        content     => Sensitive({
          type       => 'bootstrap.kubernetes.io/token',
          stringData => {
            'token-id'                       => $tokenid,
            'token-secret'                   => $tokensecret,
            'usage-bootstrap-authentication' => 'true',
          },
        }),
      }
  DOC

  ensurable do
    desc 'Whether the described resource should be present or absent (default: present)'

    newvalue(:present) do
      provider.create unless provider.exists?
    end

    newvalue(:absent) do
      provider.destroy if provider.exists?
    end

    defaultto(:present)

    def change_to_s(currentvalue, newvalue)
      shown_diff = resource.shown_diff

      if currentvalue == :absent || currentvalue.nil?
        if provider.exists_in_cluster
          if shown_diff
            "updated #{resource[:kind]} #{resource.nice_name} with #{shown_diff.inspect}"
          else
            "updated #{resource[:kind]} #{resource.nice_name}"
          end
        elsif shown_diff
          "created #{resource[:kind]} #{resource.nice_name} with #{shown_diff.inspect}"
        else
          "created #{resource[:kind]} #{resource.nice_name}"
        end
      elsif newvalue == :absent
        "removed #{resource[:kind]} #{resource.nice_name}"
      else
        super
      end
    end

    def retrieve
      prov = @resource.provider
      raise Puppet::Error, 'Could not find provider' unless prov

      prov.exists? ? :present : :absent
    end
  end

  # XXX Better way to separate name from Puppet namevar handling?
  newparam(:resource_name) do
    desc 'The name of the resource'

    validate do |value|
      raise Puppet::Error, 'Resource name must be valid' unless value.match? %r{^([a-z0-9][a-z0-9.:-]{0,251}[a-z0-9]|[a-z0-9])$}
    end
  end

  newparam(:name, namevar: true) do
    desc 'The Puppet name of the instance'
  end

  newparam(:namespace) do
    desc 'The namespace the resource is contained in'

    validate do |value|
      raise Puppet::Error, 'Namespace must be valid' unless value.match? %r{^[a-z0-9.-]{0,253}$}
    end
  end

  newparam(:kubeconfig) do
    desc 'The kubeconfig file to use for handling the resource'

    validate do |value|
      raise Puppet::Error, 'Kubeconfig path must be fully qualified' unless Puppet::Util.absolute_path?(value)
    end
  end
  newparam(:file) do
    desc 'The local file for the resource'

    validate do |value|
      raise Puppet::Error, 'File path must be fully qualified' unless Puppet::Util.absolute_path?(value)
    end
  end

  newparam(:api_version) do
    desc 'The apiVersion of the resource'
  end

  newparam(:kind) do
    desc 'The kind of the resource'
  end

  newparam(:update, boolean: true, parent: Puppet::Parameter::Boolean) do
    desc 'Whether to update the resource if the content differs'
    defaultto(:true)
  end

  newparam(:recreate, boolean: true, parent: Puppet::Parameter::Boolean) do
    desc 'Should updates be done by removal and recreation'
    defaultto(:false)
  end

  newparam(:show_diff, boolean: true, parent: Puppet::Parameter::Boolean) do
    desc 'Whether to display the difference when the resource changes. Ignored for sensitive content.'
    defaultto(:false)
  end

  newparam(:content) do
    desc <<-DOC
      The resource content, will be used as the base for the resulting Kubernetes resource.
      May be Sensitive or hold Sensitive values, which are kept out of logs, reports and the command line and patched with --patch-file (client 1.20 or newer).
      The stringData of a Secret is compared as base64 data. PUPPET_K8S_WARN_UNWRAPPED_SECRETS=true warns about Secrets that are not wrapped.
    DOC
    defaultto({})

    validate do |value|
      hash = value.is_a?(Puppet::Pops::Types::PSensitiveType::Sensitive) ? value.unwrap : value
      raise Puppet::Error, 'Content must be a valid content hash' unless hash.is_a? Hash

      raise Puppet::Error, "Can't specify apiVersion or kind in content" if %w[apiVersion kind].any? { |key| hash.key? key }
    end
  end

  validate do
    self[:resource_name] = self[:name] if self[:resource_name].nil?

    raise Puppet::Error, 'API version is required' unless self[:api_version]
    raise Puppet::Error, 'Kind is required' unless self[:kind]
  end

  autorequire(:kubeconfig) do
    [self[:kubeconfig]]
  end
  autorequire(:service) do
    ['kube-apiserver']
  end
  autorequire(:exec) do
    ['k8s apiserver wait online']
  end
  autorequire(:file) do
    [
      self[:kubeconfig],
      self[:file],
    ]
  end
  autorequire(:k8s__binary) do
    ['kubectl']
  end

  def nice_name
    return self[:name] unless self[:namespace]

    "#{self[:namespace]}/#{self[:name]}"
  end

  def secret?
    self[:kind].to_s.casecmp?('Secret')
  end

  def sensitive_content?
    parameter(:content)&.sensitive || Puppet::Util::K8s.sensitive?(self[:content])
  end

  def shown_diff
    provider.resource_diff if self[:show_diff] && !sensitive_content?
  end

  def set_sensitive_parameters(sensitive_parameters) # rubocop:disable Naming/AccessorMethodName -- overrides Puppet::Type#set_sensitive_parameters
    listed = sensitive_parameters.include?(:content)
    parameter(:content).sensitive = true if parameter(:content) && (listed || sensitive_content?)
    warn_about_sensitive_content

    super(sensitive_parameters - [:content])
  end

  def warn_about_sensitive_content
    return if self[:ensure].to_s == 'absent'

    warning('Content of a Secret is not wrapped in Sensitive, so the catalog and PuppetDB hold its values in clear; wrap the values') if warn_unwrapped_secrets? && secret? && self[:content] != {} && !sensitive_content?
    warning('show_diff is ignored: the difference of a sensitive object is never shown') if self[:show_diff] && sensitive_content?
  end

  def warn_unwrapped_secrets?
    ENV['PUPPET_K8S_WARN_UNWRAPPED_SECRETS'] == 'true'
  end
end

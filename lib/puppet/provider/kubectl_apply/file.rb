# frozen_string_literal: true

require File.expand_path('../../util/k8s', __dir__)
require 'fileutils'

# Applies resources as YAML files on disk
Puppet::Type.type(:kubectl_apply).provide(:file) do
  attr_reader :resource_diff

  def exists_in_cluster
    File.exist? resource[:file]
  end

  def exists?
    data = file_get
    return false unless data

    return true if resource[:ensure].to_s == 'absent' || resource[:update] == :false

    content_diff(data).empty?
  end

  def create
    return File.write(resource[:file], resource_hash.to_json) unless resource.sensitive_content?

    File.open(resource[:file], File::WRONLY | File::CREAT | File::TRUNC, 0o600) do |file|
      file.chmod(0o600)
      file.write resource_hash.to_json
    end
  end

  def destroy
    FileUtils.rm resource[:file]
  end

  def content_diff(content, store: true)
    diff = Puppet::Util::K8s.content_diff(desired_content, content)

    @resource_diff = diff if store
    diff
  end

  def resource_hash
    hash = desired_content.dup

    hash['apiVersion'] = resource[:api_version]
    hash['kind'] = resource[:kind]

    metadata = hash['metadata'] = (hash['metadata'] || {}).dup
    metadata['name'] = resource[:resource_name]
    metadata['namespace'] = resource[:namespace] if resource[:namespace]

    hash
  end

  private

  def desired_content
    @desired_content ||= Puppet::Util::K8s.desired_content(resource[:content], resource.secret?)
  end

  def file_get
    return nil unless File.exist? resource[:file]

    JSON.parse(File.read(resource[:file]))
  rescue StandardError
    {}
  end
end

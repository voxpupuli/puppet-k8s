# frozen_string_literal: true

require File.expand_path('../../util/k8s', __dir__)
require 'tempfile'

# Applies resources as data in a Kubernetes cluster
Puppet::Type.type(:kubectl_apply).provide(:kubectl) do
  commands kubectl: 'kubectl'
  defaultfor kernel: %r{.*}

  attr_reader :resource_diff, :exists_in_cluster

  def exists?
    data = kubectl_get
    return false unless exists_in_cluster
    return true if resource[:ensure].to_s == 'absent' || resource[:update] == false

    content_diff(data).empty?
  end

  def create
    if resource[:recreate] && resource_diff && exists_in_cluster
      with_json_file(resource_hash) do |object_path|
        kubectl_cmd 'delete', '-f', object_path, '--cascade=orphan', '--wait=false'
        kubectl_cmd 'create', '-f', object_path
      end
    elsif resource_diff && exists_in_cluster
      patch_object
    elsif !exists_in_cluster
      with_json_file(resource_hash) { |object_path| kubectl_cmd 'create', '-f', object_path }
    end
  end

  def destroy
    kubectl_cmd 'delete', resource[:kind], resource[:resource_name]
  end

  def content_diff(content, store: true)
    diff = Puppet::Util::K8s.content_diff(desired_content, content)

    @resource_diff = diff if store
    diff
  end

  def resource_hash
    metadata = (desired_content['metadata'] || {}).merge('name' => resource[:resource_name])
    metadata['namespace'] = resource[:namespace] if resource[:namespace]

    desired_content.merge(
      'apiVersion' => resource[:api_version],
      'kind' => resource[:kind],
      'metadata' => metadata,
    )
  end

  private

  def desired_content
    @desired_content ||= Puppet::Util::K8s.desired_content(resource[:content], resource.secret?)
  end

  def with_json_file(object)
    Tempfile.create('kubectl_apply') do |file|
      file.write object.to_json
      file.flush
      yield file.path
    end
  end

  def patch_object
    unless resource.sensitive_content?
      return with_json_file(resource_hash) do |object_path|
        kubectl_cmd 'patch', '-f', object_path, '-p', resource_diff.to_json, '--type', 'merge'
      end
    end

    with_json_file(sensitive_patch_body) do |patch_path|
      kubectl_cmd 'patch', resource[:kind], resource[:resource_name], '--type', 'merge', '--patch-file', patch_path
    end
  end

  def sensitive_patch_body
    return resource_diff unless last_applied_annotation_present?

    # The annotation holds an earlier copy of the values, so null it
    metadata    = resource_diff['metadata'] || {}
    annotations = (metadata['annotations'] || {}).merge(last_applied_annotation => nil)

    resource_diff.merge('metadata' => metadata.merge('annotations' => annotations))
  end

  def last_applied_annotation
    'kubectl.kubernetes.io/last-applied-configuration'
  end

  def last_applied_annotation_present?
    exists_in_cluster && !@live_object&.dig('metadata', 'annotations', last_applied_annotation).nil?
  end

  def kubectl_get
    return @live_object if @live_object

    output = kubectl_cmd 'get', resource[:kind], resource[:resource_name], '--ignore-not-found', '--output', 'json'
    @exists_in_cluster = !output.strip.empty?
    @live_object = @exists_in_cluster ? JSON.parse(output) : {}
    warn_about_last_applied_annotation
    @live_object
  rescue JSON::ParserError
    # The parser's message quotes the live object
    raise Puppet::Error, "Could not parse the live #{resource[:kind]} #{resource.nice_name} as JSON"
  end

  def warn_about_last_applied_annotation
    return unless resource.sensitive_content? && resource[:ensure].to_s != 'absent' && last_applied_annotation_present?

    resource.warning("The live object carries a #{last_applied_annotation} annotation, which holds an earlier copy of its values; remove it")
  end

  def kubectl_cmd(*args)
    return kubectl(*connection_args, *args) unless resource.sensitive_content?

    command     = [command(:kubectl), *connection_args, *args]
    stderr_text = ''
    output      = Tempfile.create('kubectl_apply_stderr') do |stderr_file|
      result      = execute(redirect_stderr(command, stderr_file.path), failonfail: false, combine: false, sensitive: true)
      stderr_text = String.new(File.read(stderr_file.path, 100_000).to_s).force_encoding(Encoding::UTF_8).scrub
      result
    end
    return output if output.exitstatus.zero?

    raise Puppet::Error, failure_message(args, output.exitstatus, stderr_text)
  end

  def redirect_stderr(command, path)
    # Puppet's execute can't send stderr to a file of its own, so the shell does
    ['/bin/sh', '-c', 'exec "$@" 2>"$0"', path, *command]
  end

  def failure_message(args, status, stderr_text)
    message = "kubectl #{args.first} #{resource[:kind]} #{resource.nice_name} failed with exit status #{status}"

    if read_call?(args)
      detail = error_lines(stderr_text)
      detail.empty? ? message : "#{message}: #{detail}"
    else
      category = error_category(stderr_text)
      category ? "#{message} (the server reported: #{category})" : message
    end
  end

  def read_call?(args)
    args.first == 'get' || (args.first == 'delete' && !args.include?('-f'))
  end

  def error_lines(text)
    starts = ['Error from server', 'error:', 'Unable to connect', 'The connection to the server']
    kept   = text.lines.map(&:strip).select { |line| line.start_with?(*starts) }

    kept.first(3).map { |line| line.split('("', 2).first.rstrip[0, 300] }.join(' ')
  end

  def error_category(text)
    categories = [
      [%r{\AError from server \(AlreadyExists\)},                                              'already exists'],
      [%r{\AError from server \(NotFound\)},                                                   'not found'],
      [%r{\A(Error from server \((Forbidden|Unauthorized)\)|error: You must be logged in)},    'forbidden or unauthorized'],
      [%r{\AError from server \(Conflict\)},                                                   'conflict'],
      [%r{\AError from server \((Invalid|BadRequest)\)},                                       'invalid'],
      [%r{\AThe [A-Za-z]+ "[^"]*" is invalid:},                                                'invalid'],
      [%r{\A(Unable to connect to the server|The connection to the server)},                   'unable to connect'],
    ]
    lines = text.lines.map(&:strip)

    categories.find { |pattern, _| lines.any? { |line| line.match?(pattern) } }&.last
  end

  def connection_args
    params = []
    params.push('--namespace', resource[:namespace]) if resource[:namespace]
    params.push('--kubeconfig', resource[:kubeconfig]) if resource[:kubeconfig]
    params
  end
end

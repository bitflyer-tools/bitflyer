# frozen_string_literal: true

require 'yaml'
require 'open3'
require 'rbconfig'
require 'tempfile'
require 'tmpdir'
require 'bitflyer/version'

describe 'RubyGems release workflow' do
  let(:root) { File.expand_path('..', __dir__) }
  let(:workflow) { YAML.safe_load_file(File.join(root, '.github/workflows/release.yaml')) }
  let(:job) { workflow.fetch('jobs').fetch('push') }
  let(:tag_check) { job.fetch('steps').find { |step| step['name'] == 'Check release tag' } }
  let(:release_job) { workflow.fetch('jobs').fetch('github-release') }

  it 'runs only for version tag pushes' do
    expect(workflow.fetch('on')).to eq('push' => { 'tags' => ['v*'] })
  end

  it 'exports the validated tag for the gem version' do
    tag = "v#{Bitflyer::VERSION}"
    _, status, outputs = check_tag(tag)
    expect(status).to be_success
    expect(outputs).to eq("tag=#{tag}\n")
  end

  it 'rejects a tag for a different gem version' do
    major, minor, patch = Bitflyer::VERSION.split('.').map(&:to_i)
    output, status, outputs = check_tag("v#{major}.#{minor}.#{patch + 1}")
    expect(status).not_to be_success
    expect(output).to include('must match the gem')
    expect(outputs).to be_empty
  end

  it 'pins every action in the publishing job to a full commit SHA' do
    actions = job.fetch('steps').filter_map { |step| step['uses'] }

    expect(actions).not_to be_empty
    expect(actions).to all(match(/\A[^@]+@[0-9a-f]{40}\z/))
  end

  it 'disables credential persistence in checkout' do
    checkout = job.fetch('steps').find { |step| step['uses']&.start_with?('actions/checkout@') }

    expect(checkout.fetch('with').fetch('persist-credentials')).to be(false)
  end

  it 'requires a strict gem build between tag validation and publication' do
    steps = job.fetch('steps')
    build = steps.fetch(steps.index(tag_check) + 1)

    expect(build.fetch('run')).to eq('gem build --strict bitflyer.gemspec --output "$RUNNER_TEMP/bitflyer.gem"')
    expect(steps.fetch(steps.index(build) + 1).fetch('uses')).to start_with('rubygems/release-gem@')
  end

  it 'gates release creation on successful gem publication and passes the validated tag' do
    expect(release_job.fetch('needs')).to eq('push')
    expect(release_job.keys).not_to include('if')
    expect(job.fetch('steps').last.fetch('uses')).to start_with('rubygems/release-gem@')
    expect(job.fetch('outputs').fetch('tag')).to eq("${{ steps.#{tag_check.fetch('id')}.outputs.tag }}")
    expect(release_job.fetch('steps').first.fetch('env')).to eq(
      'GH_REPO' => '${{ github.repository }}',
      'GH_TOKEN' => '${{ github.token }}',
      'RELEASE_TAG' => '${{ needs.push.outputs.tag }}'
    )
  end

  it 'scopes permissions to each job' do
    expect(job.fetch('permissions')).to eq('id-token' => 'write', 'contents' => 'read')
    expect(release_job.fetch('permissions')).to eq('contents' => 'write')
  end

  it 'retries the release command for the published tag with no gem publication step' do
    steps = release_job.fetch('steps')
    expect(steps.size).to eq(1)
    expect(steps.first.keys).to contain_exactly('name', 'env', 'run')

    _, _, outputs = check_tag("v#{Bitflyer::VERSION}")
    tag = outputs.delete_prefix('tag=').chomp
    Dir.mktmpdir do |directory|
      stub_gh(directory)
      [1, 0].each do |exit_status|
        env = { 'PATH' => "#{directory}:#{ENV.fetch('PATH')}", 'RELEASE_TAG' => tag,
                'GH_EXIT_STATUS' => exit_status.to_s }
        output, status = Open3.capture2e(env, 'bash', '-e', '-c', steps.first.fetch('run'))
        expect(status.exitstatus).to eq(exit_status)
        expect(output.lines(chomp: true)).to eq(['release', 'create', tag, '--verify-tag', '--generate-notes'])
      end
    end
  end

  def stub_gh(directory)
    gh = File.join(directory, 'gh')
    File.write(gh, <<~'SH')
      #!/bin/sh
      printf '%s\n' "$@"
      exit "$GH_EXIT_STATUS"
    SH
    File.chmod(0o755, gh)
  end

  def check_tag(tag)
    Tempfile.create do |file|
      env = { 'RELEASE_TAG' => tag, 'GITHUB_OUTPUT' => file.path }
      output, status = Open3.capture2e(env, RbConfig.ruby, '-e', tag_check.fetch('run'), chdir: root)
      [output, status, File.read(file.path)]
    end
  end
end

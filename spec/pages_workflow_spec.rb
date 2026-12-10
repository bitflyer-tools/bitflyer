# frozen_string_literal: true

require 'open3'
require 'yaml'

describe 'Pages workflow' do
  let(:workflow) { YAML.safe_load_file(File.expand_path('../.github/workflows/pages.yml', __dir__)) }
  let(:build) { workflow.fetch('jobs').fetch('build') }
  let(:steps) { build.fetch('steps') }
  let(:probe) { steps.find { |step| step['id'] == 'pages' } }

  it 'keeps pull request builds from replacing pending master runs' do
    expect(workflow.fetch('concurrency')).to eq(
      'group' => 'pages-${{ github.ref }}',
      'cancel-in-progress' => false
    )
  end

  it 'pins every action to a full-length commit SHA' do
    action_refs = workflow.fetch('jobs').values.flat_map { |job| job.fetch('steps') }
                          .filter_map { |step| step['uses'] }

    expect(action_refs).not_to be_empty
    expect(action_refs).to all(match(/@[0-9a-f]{40}\z/))
  end

  it 'builds documentation for pull requests before checking publishing settings on master' do
    expect(workflow.fetch('on').fetch('pull_request').fetch('paths')).to include('docs/**')
    jekyll = steps.find { |step| step['uses']&.start_with?('actions/jekyll-build-pages@') }
    expect(jekyll).not_to have_key('if')
    expect(steps.index(jekyll)).to be < steps.index(probe)
    expect(probe.fetch('if')).to eq("github.ref == 'refs/heads/master'")
  end

  it 'disables credential persistence in checkout' do
    checkout = steps.find { |step| step['uses']&.start_with?('actions/checkout@') }

    expect(checkout.fetch('with').fetch('persist-credentials')).to be(false)
  end

  it 'gates artifact upload and deployment on the same publishing decision' do
    upload = steps.find { |step| step['uses']&.start_with?('actions/upload-pages-artifact@') }
    deploy = workflow.fetch('jobs').fetch('deploy')
    expect(upload.fetch('if')).to eq("steps.pages.outputs.publish == 'true'")
    expect(build.fetch('outputs').fetch('publish')).to eq('${{ steps.pages.outputs.publish }}')
    expect(deploy.fetch('needs')).to eq('build')
    expect(deploy.fetch('if')).to eq("github.ref == 'refs/heads/master' && needs.build.outputs.publish == 'true'")
  end

  it 'skips publishing when the Pages site lookup returns 404' do
    output, status = check_source(404)
    expect(status).to be_success
    expect(output).to include('Enable GitHub Pages')
    expect(output).not_to include('publish=true')
  end

  it 'reports unexpected API failures' do
    output, status = check_source(503)
    expect(status).not_to be_success
    expect(output).to include('HTTP 503')
  end

  it 'publishes when the Pages site uses the workflow source' do
    output, status = check_source(200, 'workflow')
    expect(status).to be_success
    expect(output).to eq("publish=true\n")
  end

  it 'skips publishing when the Pages site uses the branch source' do
    output, status = check_source(200, 'legacy')
    expect(status).to be_success
    expect(output).to include('Set the Pages publishing source')
    expect(output).not_to include('publish=true')
  end

  def check_source(http_status, source = '')
    stubs = <<~BASH
      curl() { printf '%s' "$TEST_HTTP_STATUS"; }
      jq() { printf '%s' "$TEST_BUILD_TYPE"; }
    BASH
    env = { 'GITHUB_OUTPUT' => '/dev/stdout', 'TEST_HTTP_STATUS' => http_status.to_s, 'TEST_BUILD_TYPE' => source }
    Open3.capture2e(env, 'bash', '-e', '-c', stubs + probe.fetch('run'))
  end
end

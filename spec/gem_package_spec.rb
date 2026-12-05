# frozen_string_literal: true

require 'bundler'
require 'fileutils'
require 'open3'
require 'rbconfig'
require 'rubygems/package'
require 'tmpdir'

describe 'Gem package' do
  let(:root) { File.expand_path('..', __dir__) }

  def export_source(destination)
    paths, stderr, status = Open3.capture3('git', 'ls-files', '-z', chdir: root)
    expect(status.success?).to be(true), stderr
    paths.split("\0").each do |path|
      target = File.join(destination, path)
      FileUtils.mkdir_p(File.dirname(target))
      FileUtils.cp(File.join(root, path), target, preserve: true)
    end
  end

  def build_package(source, output)
    env = { 'GIT_CEILING_DIRECTORIES' => File.dirname(source) }
    stdout, stderr, status = Bundler.with_unbundled_env do
      Open3.capture3(env, RbConfig.ruby, '-S', 'gem', 'build', 'bitflyer.gemspec', '--output', output, chdir: source)
    end
    expect(status.success?).to be(true), stdout + stderr
    Gem::Package.new(output)
  end

  def expect_readme_screenshot(package, destination)
    package.extract_files(destination)
    readme = File.join(destination, 'README.md')
    reference = File.read(readme)[%r{!\[[^\]]*\]\((\.github/images/public-markets\.png)\)}, 1]

    expect(reference).not_to be_nil
    expect(File).to be_file(File.expand_path(reference, File.dirname(readme)))
  end

  it 'packages the same files and a working README screenshot from a checkout and source export' do
    Dir.mktmpdir('bitflyer-package') do |directory|
      source = File.join(directory, 'source')
      export_source(source)
      checkout = build_package(root, File.join(directory, 'checkout.gem'))
      archive = build_package(source, File.join(directory, 'archive.gem'))
      signatures = Dir.glob('sig{,-private}/**/*.rbs', base: source)

      expect(archive.contents).to include('lib/bitflyer.rb', 'exe/bitflyer-console', 'sig/bitflyer.rbs', *signatures)
      expect(archive.spec.executables).to eq(['bitflyer-console'])
      expect(archive.contents.grep(%r{\A(?:test|spec|features)/})).to be_empty
      expect(archive.contents.sort).to eq(checkout.contents.sort)
      expect_readme_screenshot(checkout, File.join(directory, 'unpacked-checkout'))
      expect_readme_screenshot(archive, File.join(directory, 'unpacked-archive'))
    end
  end
end

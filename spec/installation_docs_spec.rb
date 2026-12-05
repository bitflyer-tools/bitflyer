# frozen_string_literal: true

describe 'Installation documentation' do
  {
    'README.md' => ['Installation', 'Run examples from source'],
    'docs/getting-started.md' => ['Install the gem', 'Use the interactive console from a checkout']
  }.each do |path, (installation_heading, checkout_heading)|
    it "documents the published and source Ruby requirements in #{path}" do
      sections = File.read(File.expand_path("../#{path}", __dir__)).split(/^## /)
      installation = sections.find { |section| section.lines.first&.chomp == installation_heading }
      checkout = sections.find { |section| section.lines.first&.chomp == checkout_heading }
      minimum = Gem::Specification.load(File.expand_path('../bitflyer.gemspec', __dir__))
                                  .required_ruby_version.requirements.first.last

      expect(installation).to include('The published gem (2.1.0) requires Ruby 3.1 or later.')
      expect(checkout.split.join(' ')).to include("A checkout of `master` requires Ruby #{minimum} or later.")
      expect(checkout).to include('Bundler version', 'bundle install')
    end
  end
end

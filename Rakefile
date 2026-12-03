# frozen_string_literal: true

require 'bundler/gem_tasks'
require 'rspec/core/rake_task'

RSpec::Core::RakeTask.new(:spec)

task default: :spec

namespace :faraday do
  desc "Run Faraday's own integration specs with the Patron adapter (see spec/faraday_integration)"
  task :integration do
    version = Gem.loaded_specs.fetch('faraday').version.to_s
    checkout = "tmp/faraday-#{version}"
    # The specs are not in the faraday gem, so they come from the repository at the tag of the
    # installed version. Only spec/integration is checked out: their helpers are in the gem
    unless File.directory?("#{checkout}/spec/integration")
      rm_rf checkout
      sh 'git', 'clone', '--quiet', '--depth', '1', '--branch', "v#{version}", '--filter=blob:none',
         '--no-checkout', 'https://github.com/lostisland/faraday.git', checkout
      sh 'git', '-C', checkout, 'sparse-checkout', 'set', '--no-cone', '/spec/integration/'
      sh 'git', '-C', checkout, 'checkout', '--quiet'
    end
    sh 'rspec', '--options', 'spec/faraday_integration/.rspec', "#{checkout}/spec/integration"
  end
end

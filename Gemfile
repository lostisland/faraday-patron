# frozen_string_literal: true

source 'https://rubygems.org'
gemspec

# PATRON_GIT=<ref> runs the specs against Patron from its repository, for what is not released yet
patron_ref = ENV.fetch('PATRON_GIT', '')
unless patron_ref.empty?
  gem 'patron', git: 'https://github.com/toland/patron.git', ref: patron_ref
end

gem 'rake', '~> 13.0'
gem 'rspec', '~> 3.13'
gem 'simplecov', '~> 0.22'

gem 'async', '~> 2.25'
gem 'puma', '~> 8.0'
gem 'rack', '~> 3.1'

# Used by Faraday's integration specs (rake faraday:integration)
gem 'multipart-parser', '~> 0.1.1'

gem 'rubocop', '~> 1.93'
gem 'rubocop-packaging', '~> 0.6'
gem 'rubocop-performance', '~> 1.27'

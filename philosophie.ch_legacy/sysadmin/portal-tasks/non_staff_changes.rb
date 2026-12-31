require 'csv'
require 'fileutils'
require_relative 'lib/utils'

# Read-only. Lists the profiles, pages and events saved since a date by someone other than the portal-tasks scripts
# (a user, an editor, an admin), and writes the id lists the exports and events.rb then read. Run by the local
# non-staff-changes.py wrapper, which compares the exported rows with the sheet downloads.
# Usage: bundle exec rails runner portal-tasks/non_staff_changes.rb YYYY-MM-DD

ActiveRecord::Base.logger.level = Logger::WARN

OUT_DIR = 'tmp/non_staff_changes'.freeze
SYSTEM = 'system'.freeze

since = begin
  Date.iso8601(ARGV[0].to_s)
rescue ArgumentError
  abort('Usage: bundle exec rails runner portal-tasks/non_staff_changes.rb YYYY-MM-DD')
end
since_time = since.in_time_zone.beginning_of_day

def parse_time(value)
  Time.zone.parse(value.to_s)
rescue ArgumentError
  nil
end

FileUtils.rm_rf(OUT_DIR)
FileUtils.mkdir_p(OUT_DIR)
candidates = [] # [entity, id, key, by, date]

# Profiles: the updater history keeps login and source (user, admin; system for scripts and the console).
profiles = Profile.where('updated_at >= ?', since_time).includes(:user)
progress = Progress.new('profiles', profiles.count)
profiles.find_each do |profile|
  entries = Array(profile.last_updaters&.dig('updaters')).select do |entry|
    time = parse_time(entry['updated_at'])
    entry['source'] != SYSTEM && time && time >= since_time
  end
  if entries.any? && profile.user
    by = entries.map { |entry| entry['login'] }.uniq.join(', ') # newest first
    candidates << ['profiles', profile.user.id, profile.user.login, by, parse_time(entries.first['updated_at']).strftime('%Y-%m-%d')]
  end
  progress.tick
end
progress.finish

# Pages: updater_key is the login of the last web user, or system for scripts.
Alchemy::Page.where('updated_at >= ?', since_time).where.not(updater_key: [nil, '', SYSTEM]).find_each do |page|
  candidates << ['pages', page.id, page.urlname, page.updater_key, page.updated_at.strftime('%Y-%m-%d')]
end

# Events store no updater: a page-anchored event counts when its page was last saved by someone, a standalone one
# always (the comparison with the sheet drops what the scripts themselves wrote).
event_ids = (Event.where('updated_at >= ?', since_time).pluck(:id) +
             EventDate.where('updated_at >= ?', since_time).pluck(:event_id) +
             EventSpeaker.where('updated_at >= ?', since_time).pluck(:event_id)).uniq
Event.where(id: event_ids).includes(:page).find_each do |event|
  by = event.page_id.present? ? event.page&.updater_key.to_s : ''
  next if by == SYSTEM

  candidates << ['events', event.id, event.title.to_s, by, event.updated_at.strftime('%Y-%m-%d')]
end

CSV.open("#{OUT_DIR}/candidates.csv", 'w') do |csv|
  csv << %w[entity id key by date]
  candidates.each { |row| csv << row }
end
%w[profiles pages].each do |entity|
  File.write("#{OUT_DIR}/#{entity}_ids.txt", candidates.select { |row| row[0] == entity }.map { |row| row[1] }.join("\n"))
end
CSV.open("#{OUT_DIR}/events_get.csv", 'w') do |csv|
  csv << %w[_request id]
  candidates.select { |row| row[0] == 'events' }.each { |row| csv << ['GET', row[1]] }
end

counts = %w[profiles pages events].map { |entity| "#{entity} #{candidates.count { |row| row[0] == entity }}" }
puts "non-staff changes since #{since}: #{counts.join(', ')}"

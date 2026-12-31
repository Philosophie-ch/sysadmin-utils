require 'securerandom'
require_relative 'utils'


def generate_randomized_password
  SecureRandom.uuid.gsub('-', '')[0, 16]
end


def generate_hashed_email_address
  hash = SecureRandom.uuid.gsub('-', '')[-16, 16]
  "info-#{hash}@philosophie.ch"
end


def precompute_user_articles_map
  Rails.logger.info("Precomputing article assignments for all users...")

  user_articles_map = {}

  # Query all article-author relationships efficiently via the new join table
  article_author_pairs = AlchemyPageAuthor
    .joins(:page, :profile)
    .joins("INNER JOIN alchemy_users ON alchemy_users.profile_id = profiles.id")
    .where(alchemy_pages: { page_layout: 'article' })
    .pluck('alchemy_users.login', 'alchemy_pages.id')

  # Bulk-load all referenced pages and map id -> page to avoid per-row queries
  page_ids = article_author_pairs.map { |_, page_id| page_id }.uniq
  pages_by_id = Alchemy::Page.where(id: page_ids).includes(:language).index_by(&:id)

  article_author_pairs.each do |login, page_id|
    page = pages_by_id[page_id]
    next unless page
    user_articles_map[login] ||= []
    user_articles_map[login] << page
  end

  Rails.logger.info("Precomputed article assignments for #{user_articles_map.keys.length} users")
  user_articles_map
end


def get_assigned_articles(user)
  return Alchemy::Page.none unless user.profile

  # Use new AlchemyPageAuthor system
  Alchemy::Page
    .joins(:page_authors)
    .where(page_layout: 'article')
    .where(alchemy_page_authors: { profile_id: user.profile.id })
end


def get_page_link(page)
    retrieved_slug = Alchemy::Engine.routes.url_helpers.show_page_path({
      locale: !page.language.default ? page.language_code : nil, urlname: page.urlname
    })
    "https://www.philosophie.ch#{retrieved_slug}"
end


def update_links(new_login, old_login)
  ActiveSupport::Deprecation.behavior = [:silence]  # silence useless deprecation warnings
  Rails.logger.info("Updating links from '#{old_login}' to '#{new_login}'...")
  update_links_report = {
    status: "not started",
    old_login: old_login,
    new_login: new_login,
    error_message: "",
    error_trace: "",
    changed_essences: [],
    failed_essences: []
  }

  begin
    if old_login.blank? || new_login.blank?
      update_links_report[:status] = "error"
      update_links_report[:error_message] = "Old login or new login is blank. Skipping update_links."
      return update_links_report
    end

    if old_login == new_login
      update_links_report[:status] = "success"
      update_links_report[:error_message] = "Old login is the same as new login, no need to update links."
      return update_links_report
    end

    Rails.logger.info("\t...setup...")
    old_link_double_quotes = sprintf('/profil/%s"', old_login)
    new_link_double_quotes = sprintf('/profil/%s"', new_login)
    old_link_single_quotes = sprintf("/profil/%s'", old_login)
    new_link_single_quotes = sprintf("/profil/%s'", new_login)

    all_essences_text = Alchemy::EssenceText.all
    all_essences_richtext = Alchemy::EssenceRichtext.all

    Rails.logger.info("\t...retrieved essences, now processing...")
    # Text
    all_essences_text.each do |essence|
      begin
        body = essence.body.to_s

        if body.include?(old_link_double_quotes) || body.include?(old_link_single_quotes)

          if body.include?(old_link_double_quotes)
          new_body = body.gsub(old_link_double_quotes, new_link_double_quotes)
          elsif body.include?(old_link_single_quotes)
          new_body = body.gsub(old_link_single_quotes, new_link_single_quotes)
          end

          essence.body = new_body
          essence.save!
          essence.page.save!
          essence.page.publish!
          changed_essence = {
            e_id: essence.id,
            p_id: essence&.page&.id,
            p_urlname: essence&.page&.urlname
          }
          update_links_report[:changed_essences] << changed_essence
        end
      rescue => e
        failed_essence = {
          essence_id: essence.id,
          error_message: e.message,
          error_trace: e.backtrace.first
        }
        update_links_report[:failed_essences] << failed_essence
      end
    end
    # Richtext
    all_essences_richtext.each do |essence|
      begin
        body = essence.body.to_s

        if body.include?(old_link_double_quotes) || body.include?(old_link_single_quotes)

          if body.include?(old_link_double_quotes)
            new_body = body.gsub(old_link_double_quotes, new_link_double_quotes)
          elsif body.include?(old_link_single_quotes)
            new_body = body.gsub(old_link_single_quotes, new_link_single_quotes)
          end

          essence.body = new_body
          essence.save!
          if essence.page.nil?
            changed_essence = {
              e_id: essence.id,
              p_id: nil,
              p_urlname: "essence is not attached to a page!",
          }
          else
            essence.page.save!
            essence.page.publish!
            changed_essence = {
              e_id: essence.id,
              p_id: essence&.page&.id,
              p_urlname: essence&.page&.urlname
            }
          end
          update_links_report[:changed_essences] << changed_essence
        end
      rescue => e
        failed_essence = {
          essence_id: essence.id,
          error_message: e.message,
          error_trace: e.backtrace.first
        }
        update_links_report[:failed_essences] << failed_essence
      end
    end

    # Update report
    if update_links_report[:failed_essences].empty?
      update_links_report[:status] = "success"
      Rails.logger.info("\t...success!")
    else
      update_links_report[:status] = "partial success"
      Rails.logger.info("\t...partial success!")
    end

    return update_links_report

  rescue => e
    update_links_report[:status] = "unhandled error"
    update_links_report[:error_message] = e.message
    update_links_report[:error_trace] = e.backtrace.first
    return update_links_report
  end
end


# Server asset
def get_profile_picture_asset_name(user)
  url = user&.profile&.profile_picture_url

  if url.nil?
    return ''
  end

  unprocessed_url = unprocess_asset_urls([url])

  return unprocessed_url

end

def set_profile_picture_asset(user, new_asset_name)
  report = {
    status: 'not started',
    error_message: '',
    error_trace: ''
  }

  begin
    processed_url_array = process_asset_urls(new_asset_name)

    if processed_url_array.empty? || processed_url_array.first == ''
      user.profile.profile_picture_url = ''
      user.profile.save!
      user.save!
      report[:status] = 'success'
      return report
    end

    asset_url_check = check_asset_urls_resolve(processed_url_array)

    if asset_url_check[:status] != 'success'
      report[:status] = 'error'
      report[:error_message] = asset_url_check[:error_message]
      report[:error_trace] = asset_url_check[:error_trace]
      return report
    end

    user.profile.profile_picture_url = processed_url_array.first
    user.profile.save!
    user.save!

    report[:status] = 'success'
    return report

  rescue => e
    error_message = "Error setting profile picture for '#{user.login}': #{e.class} :: #{e.message}"
    Rails.logger.error(error_message)
    report[:status] = 'error'
    report[:error_message] = error_message
    report[:error_trace] = e.backtrace.join(" ::: ")
    return report
  end

end


NON_WEBP_IMAGE_EXTENSIONS = %w[.jpg .jpeg .png .gif .bmp .tiff .tif].freeze

# Optimize profile picture to webp if it's a non-webp image on the assets server.
# Downloads the original, compresses to webp, uploads, updates the DB, verifies,
# and renames the original to TO-DELETE-{filename} for manual cleanup.
def optimize_profile_picture_to_webp(user)
  report = { status: 'not started', error_message: '', error_trace: '', changes_made: '' }
  compression_result = nil

  begin
    current_url = user.profile&.profile_picture_url
    if current_url.blank?
      report[:status] = 'skipped'
      report[:error_message] = "No profile_picture_url set"
      return report
    end

    # Extract relative path and extension
    original_relative_path = current_url.gsub('https://assets.philosophie.ch/', '')
    ext = File.extname(original_relative_path).downcase

    unless NON_WEBP_IMAGE_EXTENSIONS.include?(ext)
      report[:status] = 'skipped'
      report[:error_message] = "Already webp or not a recognized image extension (#{ext})"
      return report
    end

    # Compute webp target path
    webp_relative_path = original_relative_path.sub(/#{Regexp.escape(ext)}$/i, '.webp')
    original_filename = File.basename(original_relative_path)

    Rails.logger.info("Optimizing profile picture for '#{user.login}': #{original_relative_path} -> #{webp_relative_path}")

    # Download original image to temp file
    download_url = AssetUrlService.generate(current_url)
    download_failed = false
    begin
      response = fetch_with_redirect(download_url)
      unless response.is_a?(Net::HTTPSuccess)
        download_failed = true
      end
    rescue => e
      Rails.logger.warn("Download failed for #{original_relative_path}: #{e.message}")
      download_failed = true
    end

    if download_failed
      # Original non-webp not found — check if a .webp version already exists
      # (happens when multiple profiles share the same image and a previous pass already converted it)
      webp_full_url = "https://assets.philosophie.ch/#{webp_relative_path}"
      webp_check = check_asset_urls_resolve([webp_full_url])

      if webp_check[:status] == 'success'
        # Webp already exists — just update the DB to point to it
        user.profile.update!(profile_picture_url: webp_full_url)
        report[:status] = 'success'
        report[:changes_made] = "profile_picture_url: #{original_relative_path} => #{webp_full_url} (webp already existed, reused)"
        return report
      else
        report[:status] = 'error'
        report[:error_message] = "Original image not found and no existing .webp version at #{webp_relative_path}"
        report[:error_trace] = "profile_tools.rb::optimize_profile_picture_to_webp::download"
        return report
      end
    end

    tmpdir = Dir.mktmpdir('profile_pic_optimize')
    tmp_source_path = File.join(tmpdir, original_filename)
    File.open(tmp_source_path, 'wb') { |f| f.write(response.body) }

    # Compress to webp
    compression_result = ImageCompressor.compress(tmp_source_path, candidate_threshold: "1KB")

    # Upload webp to assets server
    uploaded_path = FilebrowserClient.upload(compression_result.webp_path, webp_relative_path)

    # Update DB to point to new webp
    user.profile.update!(profile_picture_url: uploaded_path)

    # Verify the new URL resolves
    verify_result = check_asset_urls_resolve([uploaded_path])
    unless verify_result[:status] == 'success'
      # Rollback: restore original URL
      user.profile.update!(profile_picture_url: current_url)
      report[:status] = 'error'
      report[:error_message] = "Webp uploaded but URL verification failed: #{verify_result[:error_message]}. Rolled back to original."
      report[:error_trace] = "profile_tools.rb::optimize_profile_picture_to_webp::verify"
      return report
    end

    # All good — rename original for manual cleanup
    rename_target = "TO-DELETE-#{original_filename}"
    FilebrowserClient.rename(original_relative_path, rename_target)

    report[:status] = 'success'
    report[:changes_made] = "profile_picture_url: #{original_relative_path} => #{uploaded_path} (original renamed to #{rename_target})"
    report

  rescue => e
    report[:status] = 'error'
    report[:error_message] = "#{e.class} :: #{e.message}"
    report[:error_trace] = e.backtrace.join(" ::: ")
    report
  ensure
    compression_result&.cleanup!
    FileUtils.rm_rf(tmpdir) if defined?(tmpdir) && tmpdir && Dir.exist?(tmpdir)
  end
end


# Deprecated: avatar attachment removed from Profile model. Used only by bulk_image_migration.
def transfer_profile_picture_deprecated(user)
  report = { status: 'not started', error_message: '', error_trace: '' }
  begin
    unless user.profile&.avatar&.attached?
      report[:status] = 'error'
      report[:error_message] = "User '#{user.login}' has no portal-managed avatar attached"
      report[:error_trace] = "profile_tools.rb::transfer_profile_picture"
      return report
    end

    user.profile.avatar.open do |tempfile|
      result = ImageCompressor.compress(tempfile.path, candidate_threshold: "1KB")
      begin
        remote_path = "people-#{user.login}.webp"
        uploaded_path = FilebrowserClient.upload(result.webp_path, remote_path)

        user.profile.update_column(:profile_picture_url, uploaded_path)

        user.profile.avatar.purge

        report[:status] = 'success'
      ensure
        result.cleanup!
      end
    end

    report
  rescue => e
    report[:status] = 'error'
    report[:error_message] = "#{e.class} :: #{e.message}"
    report[:error_trace] = e.backtrace.join(" ::: ")
    report
  end
end


# Deprecated: avatar attachment removed from Profile model. Used only by bulk_image_migration.
def get_profile_picture_file_name_deprecated(user)
  profile_picture = user.profile&.avatar&.attached? ? user&.profile&.avatar&.filename.to_s : ''
  return profile_picture
end

# Portal asset (avatar removed from Profile model — always returns empty)
def get_profile_picture_file_name(user)
  ''
end


def get_last_updater(user)
  last_updater_id = user.updater_id
  last_updater = Alchemy::User.find_by(id: last_updater_id)
  return last_updater.blank? ? '' : last_updater.login
end

def get_last_updated_date(user)
  # In YYYY-MM-DD format
  return user.updated_at.strftime('%Y-%m-%d')
end


# Deprecated: avatar attachment removed from Profile model. Used only by bulk_image_migration.
def _set_profile_picture(user, new_filename)

  set_profile_picture_report = {
    new_filename: new_filename,
    status: "not started",
    error_message: "",
    error_trace: "",
  }
  begin
    Rails.logger.info("Updating profile picture for '#{user.login}'...")

    if new_filename.blank?
      Rails.logger.info("\tnew filename is blank. Skipping...")
      set_profile_picture_report[:status] = "success"
      return set_profile_picture_report
    end

    old_filename = get_profile_picture_file_name(user)

    if old_filename == new_filename
      Rails.logger.info("\tnew filename is the same as the old one. Skipping...")
      set_profile_picture_report[:status] = "success"
      return set_profile_picture_report
    end

    picture = Alchemy::Picture.find_by(image_file_name: new_filename)

    if picture.nil?
      Rails.logger.error("Picture with image_file_name '#{new_filename}' not found. Skipping...")
      set_profile_picture_report[:status] = 'error'
      set_profile_picture_report[:error_message] = "Picture with image_file_name '#{new_filename}' not found"
      set_profile_picture_report[:error_trace] = "profiles.rb::set_profile_picture"
      return set_profile_picture_report
    end

    Rails.logger.info("\t #{new_filename} found, attaching to user...")
    user.profile.avatar.attach(
      io: File.open(picture.image_file.path),
      filename: picture.image_file_name,
      content_type: picture.image_file.mime_type
    )

    user.profile.avatar.save!
    user.profile.save!
    user.save!
    Rails.logger.info("\t...success!")
    return set_profile_picture_report

  rescue => e
    set_profile_picture_report[:status] = "unhandled error"
    set_profile_picture_report[:error_message] = e.message
    set_profile_picture_report[:error_trace] = e.backtrace.first
    return set_profile_picture_report
  end
end


# Institutional affiliation tools

# 'Other' is not in Profile::AFFILIATIONS, but the portal profile form saves it when the user picks "Other".
INSTITUTIONAL_AFFILIATIONS = Profile::AFFILIATIONS + ["Other"]

INSTITUTIONAL_AFFILIATIONS_MAP = INSTITUTIONAL_AFFILIATIONS.each_with_object({}) do |ia, hash|
  hash[ia.to_s.strip.downcase] = ia
end

class InstitutionalAffiliationNotFoundError < StandardError; end

def get_institutional_affiliation(institutional_affiliation_raw)

  ia = institutional_affiliation_raw.to_s.strip.downcase

  if ia.blank?
    return ""
  end

  unless INSTITUTIONAL_AFFILIATIONS_MAP.keys.include?(ia)
    raise InstitutionalAffiliationNotFoundError, "Institutional affiliation '#{ia}' not found."
  end

  return INSTITUTIONAL_AFFILIATIONS_MAP[ia]
end


# Types of affiliation tools

class TypeOfAffiliationNotFoundError < StandardError; end

def type_of_affiliation_to_string(type_of_affiliation)
  if type_of_affiliation.blank?
    return ""
  end

  # Use the Profile model's method for translation
  begin
    Profile.human_affiliation_type_name(type_of_affiliation)
  rescue => e
    # Fallback to the affiliation type itself if translation fails
    Rails.logger.warn("Could not translate affiliation type '#{type_of_affiliation}': #{e.message}")
    type_of_affiliation
  end
end

def string_to_type_of_affiliation(string)

  if string.blank?
    return ""
  end

  # Get all possible affiliation types from the Profile model constant
  affiliation_types = Profile::AFFILIATION_TYPES

  # Try to find a matching affiliation type by comparing translations
  affiliation_types.each do |affiliation_type|
    translated = Profile.human_affiliation_type_name(affiliation_type)
    if translated == string
      return affiliation_type
    end
  end

  # If no match found, raise error
  raise TypeOfAffiliationNotFoundError, "Type of affiliation string '#{string}' not found."
end


# Comment tools
def get_user_comments(user)
  Comment.find_comments_by_user(user)
end

def get_commented_pages_urlnames(user)
  comments = get_user_comments(user)
  page_ids = comments.filter { |comment| comment.commentable_type == "Alchemy::Page" }.pluck(:commentable_id).uniq
  page_urlnames = Alchemy::Page.where(id: page_ids).pluck(:urlname)

  return page_urlnames.join(", ")
end


# Mentioned on tools

MENTIONED_ON_PAGES_TO_EXCLUDE = [

  # Home
  "index",

  # article overview pages
  "our-articles",
  ## German tree
  "willkommen",
  ## French tree
  "bienvenue",
  ## Italian tree
  "benvenuto",
  ## English tree
  "welcome",

  # profile overview pages
  "our-profiles",
  "institutional-profiles",
  "famous-philosophers",
  "our-authors",
  "swiss-philosophers",

  # region pages
  "geneve",
  "lausanne",
  "neuchatel",
  "fribourg",
  "bern",
  "basel",
  "zuerich",
  "ostschweiz",
  "zentralschweiz",
  "ticino",

  # news pages and newsletter archive
  ## German tree
  "neuigkeiten",
  "2022-03-neuigkeiten",
  "2022-04-neuigkeiten",
  "2022-05-neuigkeiten",
  "2022-06-neuigkeiten",
  "2022-08-neuigkeiten",
  "2022-09-neuigkeiten",
  "2022-10-neuigkeiten",
  "2022-11-neuigkeiten",
  "2023-01-neuigkeiten",
  ## English tree
  "news",
  "2022-03-news",
  "2022-04-news",
  "2022-05-news",
  "2022-06-news",
  "2022-08-news",
  "2022-09-news",
  "2022-10-news",
  "2022-11-news",
  "2023-01-news",
  ## French tree
  "nouvelles",
  "2023-01-nouvelles",
  "2022-11-nouvelles",
  "2022-10-nouvelles",
  "2022-09-nouvelles",
  "2022-08-nouvelles",
  "2022-06-nouvelles",
  "2022-05-nouvelles",
  "2022-04-nouvelles",
  "2022-03-nouvelles",
  ## Italian tree
  "novita",
  "2023-01-novita",
  "2022-11-novita",
  "2022-10-novita",
  "2022-09-novita",
  "2022-08-novita",
  "2022-06-novita",
  "2022-05-novita",
  "2022-04-novita",
  "2022-03-novita",

]


def get_user_profile_slug(user)
  return "profil/#{user.profile.slug}"
end

#deprecated
def get_rich_text_essences_not_in_aside_columns()
  rts_with_non_ac_parents = Alchemy::EssenceRichtext.left_outer_joins(element: :parent_element).where("alchemy_elements.parent_element_id IS NOT NULL AND parent_elements_alchemy_elements.name != ?", "aside_column")

  rts_with_no_parents = Alchemy::EssenceRichtext.left_outer_joins(element: :parent_element).where("alchemy_elements.parent_element_id IS NULL")

  return rts_with_non_ac_parents.or(rts_with_no_parents)
end

# Get all richtext essences whose richtext_essence.page.urlname is NOT in MENTIONED_ON_PAGES_TO_EXCLUDE
def get_richtext_essences_for_metioned_on()
  return Alchemy::EssenceRichtext.joins(:page).where.not("alchemy_pages.urlname": MENTIONED_ON_PAGES_TO_EXCLUDE)
end

def get_set_mentioned_pages_urlnames(user, essence_richtexts)
  profile_slug = get_user_profile_slug(user)

  richtext_element_ids = essence_richtexts.joins(:content).where("alchemy_essence_richtexts.body LIKE ? OR alchemy_essence_richtexts.body LIKE ?", "%#{profile_slug}\"%", "%#{profile_slug}'%").pluck("alchemy_contents.element_id").compact.uniq

  page_ids = Alchemy::Element.where(id: richtext_element_ids).pluck(:page_id).compact.uniq

  # Repristine mentioned on page IDs in the server
  user.profile.pages_id_mentioned_on = page_ids
  user.profile.save!
  user.save!

  # Output urlnames for report
  page_urlnames = Alchemy::Page.where(id: page_ids).pluck(:urlname)

  return page_urlnames.join(", ")
end


def get_potential_duplicates(user)
  unless user.alchemy_roles.include?("new")
    return ""
  end

  missing_fields = []
  missing_fields << "firstname" if user.firstname.blank?
  missing_fields << "lastname" if user.lastname.blank?

  unless missing_fields.empty?
    return "WARNING: cannot compute potential duplicates because #{missing_fields.join(' and ')} #{missing_fields.length > 1 ? 'are' : 'is'} empty for user '#{user.login}' (id: #{user.id})"
  end

  suggester = UsernameSuggester.new(
    raw_firstname: user.firstname,
    raw_lastname: user.lastname
  )

  pd = suggester.potential_duplicates.pluck(:slug) - [user.profile.slug]

  return pd.join(", ")

end


# Type of studies tools

TYPE_OF_STUDIES = Profile::TYPE_OF_STUDIES

TYPE_OF_STUDIES_MAP = TYPE_OF_STUDIES.each_with_object({}) do |tos, hash|
  hash[tos.to_s.strip.downcase] = tos
end

class TypeOfStudiesNotFoundError < StandardError; end

def type_of_studies_to_string(type_of_studies)
  if type_of_studies.blank?
    return ""
  end

  # Use the Profile model's method for translation
  begin
    Profile.human_type_of_studies_name(type_of_studies)
  rescue => e
    # Fallback to the type itself if translation fails
    Rails.logger.warn("Could not translate type_of_studies '#{type_of_studies}': #{e.message}")
    type_of_studies
  end
end

def string_to_type_of_studies(string)
  if string.blank?
    return nil
  end

  normalized = string.to_s.strip.downcase

  # First try direct match (e.g., "ba", "ma", "phd", "cas_other")
  if TYPE_OF_STUDIES_MAP.keys.include?(normalized)
    return TYPE_OF_STUDIES_MAP[normalized]
  end

  # Try to find a matching type by comparing translations
  TYPE_OF_STUDIES.each do |type_of_studies|
    translated = Profile.human_type_of_studies_name(type_of_studies)
    if translated.to_s.strip.downcase == normalized
      return type_of_studies
    end
  end

  # If no match found, raise error
  raise TypeOfStudiesNotFoundError, "Type of studies '#{string}' not found. Valid values: #{TYPE_OF_STUDIES.join(', ')}"
end


# SPPS access tools

SPPS_ACCESS_TYPES = Profile::SPPS_ACCESS_TYPES

class SppsAccessNotFoundError < StandardError; end

# Blank means "no change" (nil). Anything else must be one of Profile::SPPS_ACCESS_TYPES.
def parse_spps_access(string)
  value = string.to_s.strip
  return nil if value.empty?

  unless SPPS_ACCESS_TYPES.include?(value)
    raise SppsAccessNotFoundError, "Invalid spps_access '#{value}'. Must be one of: #{SPPS_ACCESS_TYPES.join(', ')}"
  end

  value
end


# Strict TRUE/FALSE parser for boolean columns; anything else fails the row
def parse_strict_boolean(string, column)
  value = string.to_s.strip.downcase
  return true if value == 'true'
  return false if value == 'false'

  raise ArgumentError, "Invalid #{column} '#{string}'. Must be TRUE or FALSE"
end


# Helper function to build error profile data
def build_error_profile_data(user, error_message, error_trace = "")
  {
    _sort: "",
    _correspondence: "",
    _todo_person: "",
    _request: "",
    alchemy_roles: user&.alchemy_roles&.join(', ') || "",
    _member_subcategory: "",
    _status_wrt_association: "",
    membership_wanted: "",
    _paid: "",
    id: user&.id || "",
    famous: "",
    _role_wrt_portal: "",
    _biblio_name: "",
    _biblio_full_name: "",
    profile_name: "",
    firstname: user&.firstname || "",
    lastname: user&.lastname || "",
    email_addresses: "",
    newsletter: "",
    gamification_enabled: "",
    academic_page: "",
    abbreviation: "",
    _function: "",
    login: user&.login || "",
    _old_login: "",
    _link: "",
    password: "",
    language: user&.language || "",
    gender: user&.gender || "",
    last_updaters: "",
    _contact_person: "",
    _contact_person_email: "",
    _articles_assigned_to_profile: "",
    _articles_assigned_to_profile_links: "",
    biblio_keys: "",
    bibliography_asset_url: "",
    biblio_keys_further_references: "",
    bibliography_further_references_asset_url: "",
    biblio_dependencies_keys: "",
    pages_commented: "",
    mentioned_on: "",
    _comments_on_contacts: "",
    institutional_affiliation: "",
    _comments_on_employment: "",
    _form_of_address: "",
    _title: "",
    type_of_affiliation: "",
    other_type_of_affiliation: "",
    type_of_studies: "",
    spps_access: "",
    _function_title: "",
    _function_standardised: "",
    country: "",
    swiss_region: "",
    _canton: "",
    cv_url: "",
    ui_language: "",
    description: "",
    website: "",
    teacher_at_institution: "",
    teacher_at_other_institution: "",
    _interests: "",
    _projects: "",
    societies: "",
    cms_public_email_toggle: "",
    profile_picture_asset: "",
    facebook_profile: "",
    public: "",
    other_personal_information: "",
    last_sign_in_at: "",
    sign_in_count: "",
    confirmed_at: "",
    potential_duplicates: "",
    portal_changes: "",
    portal_changes_date: "",

    status: 'unhandled error',
    changes_made: '',
    error_message: error_message,
    error_trace: error_trace,
    update_links_report: '',
    original_order: '',
    result_order: 0,
  }
end

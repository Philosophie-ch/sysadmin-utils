# Puts the 20 Dialectica issue pages (2020-2024) in the same order:
#   intro, issue PDF, "Table of Contents" (reference_bullet_list), "Open Access Issues of Dialectica", everything else
#
# The hand-made tables of contents are hidden, not deleted. Nothing else on the pages changes.
# The order of the bibkeys is the order of the articles in the printed issues.
#
# Usage:
#   bundle exec rails runner portal-tasks/dialectica_issue_pages.rb                       # dry run, changes nothing
#   bundle exec rails runner portal-tasks/dialectica_issue_pages.rb apply                 # all pages
#   bundle exec rails runner portal-tasks/dialectica_issue_pages.rb apply PAGE [PAGE ...] # only these pages
#   bundle exec rails runner portal-tasks/dialectica_issue_pages.rb undo FILE             # back to the state in FILE
#
# Before each page is changed, its state is written to a file in portal-tasks-reports, for undo.

require 'json'
require 'fileutils'

module DialecticaIssuePages
  LANGUAGE = 'en-UK'.freeze
  REPORTS = 'portal-tasks-reports'.freeze
  TOC_TITLE = 'Table of Contents'.freeze
  ISSUES_TITLE = 'Open Access Issues of Dialectica'.freeze
  ISSUES_MODEL = 'dialectica-74-1-2020'.freeze # its list of issues is copied to the pages without one

  PAGES = {
    'dialectica-74-1-2020' => %w[blum_ph:2020 conitzer:2020 elzein:2020 roelofs_l:2020 oconaill_d:2020 goh_hxj:2020 daoust_mk:2020a macbride:2020 schaerli_m:2020 taieb_h:2020],
    'dialectica-74-2-2020' => %w[michels_r:2020 benyami:2020 dicher:2020c kim_jo:2020 reinmuth_f:2020 sagi_gi:2020 cook_rt:2020 djordjevic:2020],
    'dialectica-74-3-2020' => %w[muller_fa:2020 vollet_jh:2020 dixon_j:2020 baratella_r:2020 zimmerman_dw:2020 campdelacreu-etal:2020 morvarid_m:2020 stephenson_a:2020 wilson_al:2020b daly_ch:2020],
    'dialectica-74-4-2020' => %w[stevens_g:2020 cox_r:2020 liberman_a:2020 finocchiaro_p:2020 donaldson_t:2020],
    'dialectica-75-1-2021' => %w[nicolas_d:2021 schneider_le:2021 burnston:2021 weintraub_r:2021 vanrie-vandyck:2021 laasik:2021],
    'dialectica-75-2-2021' => %w[berghofer_p:2021 andow_j:2021 caputo_s:2021 paterson_n:2021 mueller_jm:2021 dees_mk:2021],
    'dialectica-75-3-2021' => %w[warren_ja:2021 pismenny:2021 gessell_b:2021 sekatskaya-schurz:2021 muehlebach_d:2021a melchior:2021 schwabe_u:2021 ronnowrasmussen:2021a],
    'dialectica-75-4-2021' => %w[krstic:2021 coates_as:2021 cohnitz-nicolai:2021 francescotti:2021 milona:2021],
    'dialectica-76-1-2022' => %w[andreas-guenther:2022 solomyak:2022 stemeroff:2022 felka:2022 billon_a-vellozzo:2022],
    'dialectica-76-2-2022' => %w[plate_j:2022 dixon_s:2022 leo_j:2022 macbride:2022 orilia:2022 macbride-orilia:2022 zalta:2022],
    'dialectica-76-3-2022' => %w[fischer_s:2022 mizrahi_v:2022 busse_r:2022],
    'dialectica-76-4-2022' => %w[bernath_l-paar:2022 winokur:2022 irikefe:2022 marshall_d:2022 schuman_bf:2022 sheng_ee:2022],
    'dialectica-77-1-2023' => %w[smit_jp-buekens:2023 zhang_l-horsten:2023 rooney_jd:2023 spohn:2023 hodroj_b-etal:2023],
    'dialectica-77-2-2023' => %w[guengoer:2023 ketland:2023 contu:2023 licon:2023 nolan_dp:2023],
    'dialectica-77-3-2023' => %w[patterson_a:2023 lanzet_r:2023 pagano_e:2023 galli_s:2023 deflorio-frigerio:2023 baehni_a:2023 humbertdroz:2023a simon_jon:2023],
    'dialectica-77-4-2023' => %w[leuenberger_s:2023 janssenlauret:2023 oconaill_d-pearson:2023 billon_a:2023 simsek_m:2023 kappes_y:2023],
    'dialectica-78-1-2024' => %w[blum_ph:2024 francen:2024 mariscal_c-rondel:2024 cleeveley_h:2024 stanton_kh:2024 wawer:2024],
    'dialectica-78-2-2024' => %w[skrzypek:2024 paolinipaoletti:2024 warta_cc:2024 squires_d:2024 pinheirodasilva:2024 pell_s:2024],
    'dialectica-78-3-2024' => %w[litland:2024 wringe_b:2024 demirli-zenker:2024 rossi_m:2024 osborn_n:2024],
    'dialectica-78-4-2024' => %w[freivogel_a:2024 peterson_e:2024 toner_p:2024 imaguire:2024 blumson-joaquin:2024]
  }.freeze

  module_function

  def find_page(urlname)
    Alchemy::Page.find_by!(urlname: urlname, language_code: LANGUAGE)
  end

  # The elements of the main column, hidden ones included, in order
  def main_elements(page)
    Alchemy::Element.where(page_id: page.id, parent_element_id: nil, fixed: false).where.not(position: nil).order(:position).to_a
  end

  def body(element, content)
    element.content_by_name(content)&.essence&.body.to_s
  end

  def plain(element)
    ActionController::Base.helpers.strip_tags(body(element, 'text')).gsub(/[[:space:]]+/, ' ').strip
  end

  def title?(element, title)
    element.name == 'title_block' && plain(element) == title
  end

  # The title and the text block right after it
  def section(elements, title)
    index = elements.index { |e| title?(e, title) && e.public }
    return [nil, nil] unless index

    text = elements[index + 1]
    [elements[index], text&.name == 'text_block' ? text : nil]
  end

  def pdf_url(urlname)
    _, volume, issue, = urlname.split('-')
    "https://assets.philosophie.ch/dialectica/dial.v#{volume}.i#{issue}.pdf"
  end

  # What the page needs. Reads only.
  def plan(urlname, bibkeys)
    page = find_page(urlname)
    elements = main_elements(page)
    problems = []
    problems << "locked in the editor by user #{page.locked_by}" if page.locked_by
    missing = bibkeys - Publication.published_by_bibkeys(bibkeys).map(&:bibkey)
    problems << "no published article for #{missing.join(', ')}" if missing.any?

    intro = elements.find { |e| e.name == 'intro' }
    pdfs = elements.select { |e| e.name == 'pdf_block' }
    lists = elements.select { |e| e.name == 'reference_bullet_list' }
    problems << 'no intro' unless intro
    problems << "#{pdfs.size} PDF blocks" if pdfs.size > 1
    problems << "#{lists.size} bibkey lists" if lists.size > 1
    problems << 'its bibkey list was edited by hand: correct it in the editor' if lists.one? && body(lists.first, 'bibkeys') != list_value(bibkeys)
    problems << "other PDF: #{body(pdfs.first, 'pdf_asset_url')}" if pdfs.one? && body(pdfs.first, 'pdf_asset_url') != pdf_url(urlname)

    toc_title, = section(elements, TOC_TITLE)
    issues_title, issues_text = section(elements, ISSUES_TITLE)
    problems << 'list of issues without a text block' if issues_title && issues_text.nil?

    # Old contents: every other title "Table of Contents", and the text block after each of these titles
    old = elements.each_with_index.flat_map do |element, index|
      next [] unless title?(element, TOC_TITLE)

      text = elements[index + 1]
      [(element unless element == toc_title), (text if text&.name == 'text_block')]
    end
    old = old.compact.select(&:public)

    { page: page, elements: elements, problems: problems, bibkeys: bibkeys, intro: intro, pdf: pdfs.first, toc_title: toc_title,
      list: lists.first, issues_title: issues_title, issues_text: issues_text, old: old }
  end

  def create(page, name, contents)
    element = Alchemy::Element.create!(page: page, name: name, public: true)
    contents.each { |content, value| element.content_by_name(content).essence.update!(body: value) }
    element
  end

  def list_value(bibkeys)
    bibkeys.join(', ')
  end

  def wanted_order(plan)
    first = plan.values_at(:intro, :pdf, :toc_title, :list, :issues_title, :issues_text).compact
    first + (plan[:elements] - first)
  end

  def describe(plan)
    steps = []
    steps << "add the PDF #{pdf_url(plan[:page].urlname)}" unless plan[:pdf]
    steps << "add the title \"#{TOC_TITLE}\"" unless plan[:toc_title]
    steps << "add the list of #{plan[:bibkeys].size} articles" unless plan[:list]
    steps << "add \"#{ISSUES_TITLE}\"" unless plan[:issues_title]
    steps << "hide #{plan[:old].map { |e| "#{e.name} #{e.id} (\"#{plain(e)[0, 40]}\")" }.join(', ')}" if plan[:old].any?
    steps << 'change the order' if steps.any? || wanted_order(plan) != plan[:elements]
    steps
  end

  def apply(plan, model)
    page = plan[:page]
    before = plan[:elements].map { |e| { id: e.id, position: e.position, public: e.public } }
    file = nil
    Alchemy::Element.transaction do
      plan[:pdf] ||= create(page, 'pdf_block', 'pdf_asset_url' => pdf_url(page.urlname))
      plan[:toc_title] ||= create(page, 'title_block', 'text' => model[:toc_title])
      plan[:list] ||= create(page, 'reference_bullet_list', 'bibkeys' => list_value(plan[:bibkeys]))
      unless plan[:issues_title]
        plan[:issues_title] = create(page, 'title_block', 'text' => model[:issues_title])
        plan[:issues_text] = create(page, 'text_block', 'text' => model[:issues_text])
      end

      created = plan.values_at(:pdf, :toc_title, :list, :issues_title, :issues_text).map(&:id) - before.map { |e| e[:id] }
      file = File.join(REPORTS, "#{Time.current.strftime('%y%m%d_%H%M%S')}_#{page.urlname}_before.json")
      FileUtils.mkdir_p(REPORTS)
      File.write(file, JSON.pretty_generate(page: page.urlname, page_id: page.id, elements: before, created: created))

      plan[:old].each { |e| e.update_columns(public: false, updated_at: Time.current) }
      wanted_order(plan).each_with_index { |e, index| e.update_columns(position: index + 1) }
      page.publish! # new published_at: the page cache depends on it
    end
    puts "   DONE. Undo file: #{file}"
  end

  def undo(file)
    state = JSON.parse(File.read(file))
    page = Alchemy::Page.find(state['page_id'])
    raise "#{page.urlname} is locked in the editor by user #{page.locked_by}" if page.locked_by

    Alchemy::Element.transaction do
      Alchemy::Element.where(id: state['created'], page_id: page.id).each(&:destroy!)
      state['elements'].each do |e|
        Alchemy::Element.where(id: e['id'], page_id: page.id)
                        .update_all(position: e['position'], public: e['public'], updated_at: Time.current)
      end
      page.publish!
    end
    puts "#{page.urlname}: back to the state in #{file}"
  end

  def run(args)
    mode = args.shift || 'dry-run'
    return undo(args.fetch(0)) if mode == 'undo'
    raise "unknown mode #{mode}: use apply, undo FILE or nothing" unless %w[dry-run apply].include?(mode)

    unknown = args - PAGES.keys
    raise "unknown pages: #{unknown.join(', ')}" if unknown.any?

    model_elements = main_elements(find_page(ISSUES_MODEL))
    toc_title, = section(model_elements, TOC_TITLE)
    issues_title, issues_text = section(model_elements, ISSUES_TITLE)
    raise "#{ISSUES_MODEL} has no contents title or no list of issues to copy" unless toc_title && issues_title && issues_text

    model = { toc_title: body(toc_title, 'text'), issues_title: body(issues_title, 'text'), issues_text: body(issues_text, 'text') }

    puts mode == 'apply' ? '=== APPLY' : '=== DRY RUN, nothing is changed'
    PAGES.slice(*(args.presence || PAGES.keys)).each do |urlname, bibkeys|
      plan = plan(urlname, bibkeys)
      steps = describe(plan)
      puts "#{urlname} (page #{plan[:page].id})"
      if plan[:problems].any?
        puts "   SKIPPED: #{plan[:problems].join('; ')}"
      elsif steps.empty?
        puts '   nothing to do'
      else
        steps.each { |step| puts "   - #{step}" }
        apply(plan, model) if mode == 'apply'
      end
    end
  end
end

ActiveRecord::Base.logger.level = Logger::WARN
ActiveSupport::Deprecation.silenced = true
DialecticaIssuePages.run(ARGV.dup)

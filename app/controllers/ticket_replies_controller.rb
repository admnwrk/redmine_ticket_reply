require 'uri'

class TicketRepliesController < ApplicationController
  before_action :find_issue, :authorize_reply

  def new
    @to       = default_recipient
    @cc       = default_cc
    @bcc      = ''
    @template = detect_template(@to)
    @subject  = mail_subject
    @body     = ''
    @canned   = canned_responses
    @recent_journals = recent_journals
    @from_options  = from_options
    @from_mode     = 'default'
    @from_preview  = from_options.to_h { |label, value| [value, resolve_from(value)] }
    @system_mailbox_address = system_mailbox_address
  end

  def create
    @to       = params[:to].to_s.strip
    @cc       = params[:cc].to_s.strip
    @bcc      = params[:bcc].to_s.strip
    @template = params[:template].presence || detect_template(@to)
    @subject  = (params[:subject].presence || mail_subject).to_s.gsub(/[\r\n]+/, ' ').strip
    @body     = params[:body].to_s
    @canned   = canned_responses
    @recent_journals = recent_journals
    @from_options = from_options
    @from_mode    = params[:from_mode].presence || 'default'
    @from_mode    = 'default' unless @from_options.any? { |_, v| v == @from_mode }
    @from_preview = @from_options.to_h { |_, value| [value, resolve_from(value)] }
    @system_mailbox_address = system_mailbox_address
    from_addr     = resolve_from(@from_mode)

    # Bei "Eigene Adresse" geht die Mail vom persoenlichen Postfach raus; das
    # System-Postfach (IMAP-Abholung) muss daher in CC, sonst laeuft die
    # Ticket-Zuordnung nachfolgender Antworten leer.
    if @from_mode == 'user_address' && system_mailbox_address.present?
      cc_list = split_addrs(@cc)
      unless cc_list.any? { |a| addr_email(a).casecmp?(system_mailbox_address) }
        cc_list << system_mailbox_address
        @cc = cc_list.join(', ')
      end
    end

    attachment_ids     = Array(params[:attachment_ids]).map(&:to_i)
    existing_files     = @issue.attachments.select { |a| attachment_ids.include?(a.id) }
    inline_attachments = resolve_inline_attachments(params[:inline_attachment_tokens])
    history_text       = params[:include_history].present? ? build_history_text : nil
    close_request      = params[:close_ticket].present?

    if @to.blank? || @body.strip.blank?
      flash.now[:error] = l(:error_reply_missing_fields, default: 'Empfaenger und Text sind erforderlich.')
      return render :new
    end

    # Sicherheit: jede Empfaengeradresse validieren (Format + keine
    # Steuerzeichen). Blockt fehlerhafte Sends und jegliche Header-Injection.
    bad = invalid_addresses(split_addrs(@to) + split_addrs(@cc) + split_addrs(@bcc))
    if bad.any?
      flash.now[:error] = l(:error_reply_invalid_address, list: bad.join(', '),
                            default: 'Ungueltige E-Mail-Adresse(n): %{list}')
      return render :new
    end

    # Erst NACH allen Validierungen echte Attachments anlegen (siehe
    # create_and_attach_uploads) - sonst wuerde bei einem abgebrochenen Versand
    # trotzdem schon eine Datei am Ticket haengen bleiben.
    new_files = create_and_attach_uploads(params[:uploads])
    files     = existing_files + new_files

    # Platzhalter (z. B. {{agent_name}}) werden bei Textbausteinen bereits beim
    # Einfuegen aufgeloest; hier zusaetzlich fuer frei getippte/editierte Texte,
    # damit Vorschau und tatsaechlich versendete Mail garantiert uebereinstimmen.
    @subject  = substitute(@subject)
    @body     = finalize_body(@body)
    body_html = render_markup(@body, inline_attachments)
    body_html = cid_placeholder_html(body_html, inline_attachments)

    delivery = TicketReplyMailer.reply(
      issue:        @issue,
      to:           split_addrs(@to),
      cc:           split_addrs(@cc),
      bcc:          split_addrs(@bcc),
      subject:      @subject,
      body:         @body,
      body_html:    body_html,
      template:     @template,
      from:         from_addr,
      files:        files,
      inline_images: inline_attachments,
      history_text: history_text,
      author:       User.current
    )

    # Zustellfehler IMMER sichtbar machen (Rails verschluckt sie in Produktion sonst).
    message = delivery.message
    message.perform_deliveries    = true
    message.raise_delivery_errors = true

    Rails.logger.info(
      "[TicketReply] Issue ##{@issue.id}: sende von #{message.from.inspect} " \
      "an=#{split_addrs(@to).inspect} cc=#{split_addrs(@cc).inspect} bcc=#{split_addrs(@bcc).inspect} " \
      "via #{TicketReplyMailer.delivery_method} (#{TicketReplyMailer.smtp_settings[:address] rescue 'n/a'})"
    )

    @send_attempt = { message: message, from_addr: from_addr }
    delivery.deliver_now
    Rails.logger.info("[TicketReply] Issue ##{@issue.id}: gesendet, Message-ID=#{message.message_id}")
    record_send_log('sent')
    @send_logged = true

    # Mail ist raus. Notiz protokollieren und ggf. schliessen (best effort).
    note = build_send_note(files, history_text.present?, close_request)
    closed, close_error = finalize_issue(note, close_request, inline_attachments)

    flash[:notice] = l(:notice_reply_sent, default: 'E-Mail wurde gesendet.')
    flash[:notice] = "#{flash[:notice]} #{l(:notice_ticket_closed, default: 'Ticket geschlossen.')}" if closed
    if close_request && !closed
      flash[:warning] = "#{l(:warning_close_failed, default: 'Ticket konnte nicht geschlossen werden:')} #{close_error}"
    end

    redirect_to issue_path(@issue)
  rescue StandardError => e
    Rails.logger.error("[TicketReply] FEHLER beim Senden (Issue ##{@issue&.id}): #{e.class}: #{e.message}")
    Rails.logger.error(e.backtrace.first(5).join("\n")) if e.backtrace
    # Nur wenn der Versand selbst scheiterte (nicht, wenn danach z. B. die Notiz scheitert).
    record_send_log('failed', e) if @send_attempt && !@send_logged
    # Nur generische Meldung an den Benutzer; Details ausschliesslich im Log.
    flash.now[:error] = l(:error_reply_failed, default: 'Senden fehlgeschlagen. Details siehe Server-Log.')
    render :new
  end

  # AJAX-Vorschau: rendert den Text mit der konfigurierten Redmine-Textauszeichnung.
  def preview
    render html: render_markup(params[:body].to_s)
  rescue StandardError => e
    Rails.logger.warn("[TicketReply] preview: #{e.class}: #{e.message}")
    render plain: l(:error_preview_failed, default: 'Vorschau nicht verfuegbar.')
  end

  # AJAX-Vorschau der VOLLSTAENDIGEN Mail (Kopfzeilen + Text), exakt wie sie beim
  # Empfaenger ankommt: gleiche Platzhalter-Aufloesung, Signatur und Textauszeichnung
  # wie im tatsaechlichen Versand (create). Rein lesend, verschickt/speichert nichts.
  def preview_email
    to      = params[:to].to_s.strip
    cc      = params[:cc].to_s.strip
    bcc     = params[:bcc].to_s.strip
    from_mode = params[:from_mode].presence || 'default'
    from_mode = 'default' unless from_options.any? { |_, v| v == from_mode }

    subject = substitute((params[:subject].presence || mail_subject).to_s.gsub(/[\r\n]+/, ' ').strip)
    body    = finalize_body(params[:body].to_s)

    attachment_ids   = Array(params[:attachment_ids]).map(&:to_i)
    existing_names    = @issue.attachments.select { |a| attachment_ids.include?(a.id) }.map(&:filename)
    # Neu ausgewaehlte Uploads liegen im Formular nur als lokale Dateien vor (noch nicht
    # hochgeladen) - der Client schickt hier nur die Dateinamen zur Anzeige mit, es wird
    # keine Datei tatsaechlich uebertragen/verarbeitet (reine Lese-Vorschau).
    new_upload_names  = Array(params[:new_upload_names]).map(&:to_s).reject(&:blank?)
    attachment_names  = existing_names + new_upload_names
    inline_attachments = resolve_inline_attachments(params[:inline_attachment_tokens])

    # Vorschau bleibt bei den echten Redmine-Download-URLs (keine cid:-Platzhalter):
    # der Agent betrachtet dies im eigenen, eingeloggten Browser - anders als beim
    # tatsaechlichen Mailversand, wo der Empfaenger i. d. R. keinen Redmine-Zugriff hat.
    render html: email_preview_html(
      from:    resolve_from(from_mode),
      to:      to,
      cc:      cc,
      bcc:     bcc,
      subject: subject,
      body_html: render_markup(body, inline_attachments),
      attachment_names: attachment_names
    )
  rescue StandardError => e
    Rails.logger.warn("[TicketReply] preview_email: #{e.class}: #{e.message}")
    render plain: l(:error_preview_failed, default: 'Vorschau nicht verfuegbar.'), status: :unprocessable_entity
  end

  # Nimmt eine per Drag&Drop/Auswahl ins Editor-Fenster gezogene Datei entgegen und
  # legt sie ueber Redmines eigenes Attachment-Ablageverfahren als "unattached" Anhang
  # mit Token ab - exakt der Mechanismus, den Redmine-Ticketformulare selbst fuer
  # Bild-Drag&Drop in Beschreibung/Kommentare nutzen (Attachment#token, spaeter beim
  # Speichern ueber den Token aufgeloest und dem eigentlichen Objekt zugeordnet).
  def upload_attachment
    attachment = Attachment.new(file: request.raw_post)
    attachment.author       = User.current
    attachment.filename     = params[:filename].presence || 'upload'
    attachment.content_type = request.media_type
    if attachment.save
      render json: { upload: { id: attachment.id, token: attachment.token } }
    else
      render json: { error: attachment.errors.full_messages.join(', ') }, status: :unprocessable_entity
    end
  rescue StandardError => e
    Rails.logger.error("[TicketReply] upload_attachment: #{e.class}: #{e.message}")
    render json: { error: e.message }, status: :internal_server_error
  end

  private

  def find_issue
    @issue   = Issue.find(params[:issue_id])
    # Sicherheit: Ticket-Ebenen-Sichtbarkeit erzwingen (die Modul-/Rechte-
    # pruefung allein deckt z. B. "nur eigene Tickets" nicht ab). Verhindert
    # das Antworten auf / Exfiltrieren von nicht sichtbaren Tickets.
    return render_403 unless @issue.visible?

    @project = @issue.project
  rescue ActiveRecord::RecordNotFound
    render_404
  end

  def authorize_reply
    deny_access unless User.current.allowed_to?(:send_ticket_reply, @issue.project)
  end

  # Versandprotokoll (Administration -> Mail-Protokoll). BCC nur als Anzahl.
  def record_send_log(status, error = nil)
    message = @send_attempt[:message]
    TicketReplyLog.record!(
      issue_id:    @issue.id,
      user_id:     User.current.id,
      mail_from:   Array(message.from).join(', ').presence || @send_attempt[:from_addr].to_s,
      mail_to:     split_addrs(@to).join(', '),
      mail_cc:     split_addrs(@cc).join(', '),
      bcc_count:   split_addrs(@bcc).size,
      subject:     @subject,
      message_id:  (message.message_id if status == 'sent'),
      status:      status,
      error_class: error&.class&.name
    )
  end

  def plugin_setting(key)
    Setting.plugin_redmine_ticket_reply[key].to_s
  end

  def internal_domain
    plugin_setting('internal_domain').downcase.strip
  end

  def contact
    @contact = TicketReplyContact.find_by(issue_id: @issue.id) unless defined?(@contact)
    @contact
  end

  def own_addresses
    list  = [plugin_setting('from_address'), plugin_setting('reply_to'), Setting.mail_from.to_s]
    list += plugin_setting('own_addresses').split(/[,;]/)
    list.map { |a| a.to_s.downcase.strip }.reject(&:blank?).uniq
  end

  # Letzter Mail-Absender; sonst Autor-Mail; sonst leer.
  def default_recipient
    contact&.mail_from.presence || @issue.author&.mail.presence || ''
  end

  # Uebrige Empfaenger der letzten Mail (To + Cc) ohne eigene Postfaecher und
  # ohne den Absender selbst -> fuer Reply-All.
  def default_cc
    c = contact
    return '' unless c
    own    = own_addresses
    sender = addr_email(c.mail_from.to_s.strip).downcase
    recips = split_addrs(c.mail_to.to_s) + split_addrs(c.mail_cc.to_s)
    recips.reject { |a|
            mail = addr_email(a).downcase
            own.include?(mail) || mail == sender
          }
          .uniq
          .join(', ')
  end

  # ---- Absender (From) -----------------------------------------------------
  def default_from_address
    plugin_setting('from_address').presence || Setting.mail_from
  end

  # Nur die reine Mailadresse aus der System-Absenderangabe, auch wenn dort
  # bereits ein Anzeigename steht (z.B. "Info-Postfach <info@mail-adresse.com>").
  def from_email_only
    Mail::Address.new(default_from_address.to_s).address.presence || default_from_address.to_s
  rescue StandardError
    default_from_address.to_s
  end

  # Das per IMAP abgeholte System-Postfach (Reply-To, sonst From). Wird bei
  # "Eigene Adresse" automatisch in CC eingetragen, damit Antworten weiterhin
  # dem Ticket zugeordnet werden koennen.
  def system_mailbox_address
    raw = plugin_setting('reply_to').presence || default_from_address
    Mail::Address.new(raw.to_s).address.presence || raw.to_s
  rescue StandardError
    raw.to_s
  end

  def user_display_name_present?
    User.current.firstname.present? && User.current.lastname.present?
  end

  # Optionen fuers "Von"-Dropdown im Formular. "Mit Namen" nur, wenn der
  # Benutzer (z.B. per LDAP) einen Vor-/Nachnamen hinterlegt hat; "Eigene
  # Adresse" nur, wenn per Konfiguration erlaubt und eine Mailadresse gepflegt ist.
  def from_options
    opts = [[l(:label_from_default, default: 'Standard'), 'default']]
    opts << [l(:label_from_named, default: 'Mit Namen'), 'named'] if user_display_name_present?
    if plugin_setting('allow_user_full_address') == '1' && User.current.mail.present?
      opts << [l(:label_from_user_address, default: 'Eigene Adresse'), 'user_address']
    end
    opts
  end

  # Liefert die tatsaechliche From-Angabe fuer den gewaehlten Modus. Bei
  # "named" bleibt die Mailadresse (System) unveraendert, nur der Anzeigename
  # wird um Prefix + Benutzername ergaenzt. Bei "user_address" wird die im
  # Benutzerkonto hinterlegte Mailadresse als Absender verwendet.
  def resolve_from(mode)
    case mode
    when 'named'
      return default_from_address unless user_display_name_present?
      prefix = plugin_setting('from_display_prefix').strip
      label  = [prefix, User.current.name.to_s].reject(&:blank?).join(' ')
      "#{label} <#{from_email_only}>"
    when 'user_address'
      return default_from_address unless plugin_setting('allow_user_full_address') == '1' && User.current.mail.present?
      "#{User.current.name} <#{User.current.mail}>"
    else
      default_from_address
    end
  end

  def detect_template(to)
    dom   = internal_domain
    addrs = split_addrs(to)
    return 'external' if dom.blank? || addrs.empty?
    addrs.all? { |a| addr_email(a).downcase.end_with?("@#{dom}") } ? 'internal' : 'external'
  end

  def mail_subject
    "[##{@issue.id}] #{@issue.subject}"
  end

  # Zerlegt eine Empfaengerliste an "," und ";". Beide Trennzeichen duerfen
  # innerhalb eines Anzeigenamens vorkommen, solange dieser in Anfuehrungszeichen
  # steht ("Nachname, Vorname" <a@b.de>), bzw. innerhalb der spitzen Klammern -
  # deshalb wird zeichenweise geparst statt stumpf gesplittet.
  def split_addrs(str)
    out      = []
    current  = +''
    in_quote = false
    in_angle = false
    escaped  = false

    str.to_s.each_char do |ch|
      if escaped
        current << ch
        escaped = false
        next
      end

      case ch
      when '\\'
        current << ch
        escaped = true if in_quote
      when '"'
        in_quote = !in_quote
        current << ch
      when '<'
        in_angle = true unless in_quote
        current << ch
      when '>'
        in_angle = false unless in_quote
        current << ch
      when ',', ';'
        if in_quote || in_angle
          current << ch
        else
          out << current
          current = +''
        end
      else
        current << ch
      end
    end
    out << current

    out.map(&:strip).reject(&:blank?)
  end

  # Reine Mailadresse eines Eintrags, der auch als "Vorname Nachname <a@b.de>"
  # vorliegen kann. Fuer Vergleiche (eigene Postfaecher, interne Domaene) und
  # als Grundlage der Format-Pruefung.
  def addr_email(entry)
    Mail::Address.new(entry.to_s).address.presence || entry.to_s
  rescue StandardError
    entry.to_s
  end

  # Liefert die nicht valide formatierten Eintraege zurueck (leeres Array = alles ok).
  # Geprueft wird die Mailadresse selbst gegen URI::MailTo::EMAIL_REGEXP (\A..\z-
  # verankert) und zusaetzlich der komplette Eintrag auf Steuerzeichen - damit
  # bleibt Header-Injection auch ueber den Anzeigenamen ausgeschlossen.
  def invalid_addresses(list)
    list.reject do |entry|
      raw = entry.to_s
      next true if raw.match?(URI::MailTo::EMAIL_REGEXP) # nackte Adresse: ok

      email = addr_email(raw)
      email.present? &&
        email != raw &&
        email.match?(URI::MailTo::EMAIL_REGEXP) &&
        !raw.match?(/[\r\n\x00]/)
    end
  end

  # ---- Markup / Vorschau --------------------------------------------------
  # Rendert wie ein Ticket-Kommentar (Markdown gemaess Redmine-Einstellung).
  #
  # Bestaetigt per Test: CommonMark selbst funktioniert (externe Bild-URLs werden
  # korrekt gerendert). Bei einer BLOSSEN Dateinamen-Referenz wie ![](datei.png)
  # versucht Redmine dagegen intern, das gegen eine Anhangsliste aufzuloesen - ohne
  # Treffer bleibt der rohe Markdown-Text stehen (kein kaputtes <img>, sondern
  # gar keine Umwandlung). object: @issue allein reicht NICHT: unsere per
  # Drag&Drop hochgeladenen Bilder sind bewusst NICHT an @issue haengen (noch
  # unattached, siehe upload_attachment), also liefert @issue.attachments keinen
  # Treffer. Deshalb zusaetzlich attachments: - das ist der Mechanismus, mit dem
  # Redmine Text gegen eine explizite, noch nicht gespeicherte Anhangsliste
  # aufloest (z. B. fuer genau diesen "Vorschau vor dem Speichern"-Anwendungsfall).
  def render_markup(text, attachments = [])
    view_context.textilizable(text.to_s, object: @issue, attachments: attachments)
  rescue StandardError => e
    Rails.logger.warn("[TicketReply] render_markup: #{e.class}: #{e.message}")
    # Fehlerdetails zusaetzlich als HTML-Kommentar (per Element-Inspector im
    # AJAX-eingefuegten Vorschau-DOM sichtbar) - erleichtert die Diagnose, wenn
    # kein Zugriff auf das Server-Log besteht. Enthaelt keine Nutzereingaben.
    debug = "<!-- render_markup failed: #{ERB::Util.h("#{e.class}: #{e.message}")} -->\n"
    (debug + '<p>' + ERB::Util.h(text.to_s).gsub("\n", "<br>\n") + '</p>').html_safe
  end

  # Loest per Formular uebermittelte Attachment-Tokens (aus upload_attachment) zu den
  # tatsaechlichen (noch unattached) Attachment-Datensaetzen auf.
  def resolve_inline_attachments(tokens)
    Array(tokens).filter_map { |t| Attachment.find_by_token(t.to_s) }
  end

  # Nur fuer den tatsaechlichen Versand: ersetzt die von Redmines eigener
  # Attachment-Aufloesung erzeugte echte Download-URL (/attachments/download/ID/...)
  # durch einen neutralen Platzhalter-Marker. Der Mailer loest diesen erst kurz vor
  # dem Versand in die von ActionMailer generierte echte cid:-Referenz auf (die ist
  # vorher schlicht noch nicht bekannt). Der Empfaenger-Server steht hinter einer
  # Firewall und koennte den echten Download-Link ohnehin nie erreichen - das Bild
  # MUSS als eingebetteter MIME-Anhang mitgeschickt werden, nicht nur verlinkt.
  #
  # Fuer die reine Vorschau ist KEINE Ersetzung noetig: die von Redmine aufgeloeste
  # echte Download-URL ist im eingeloggten Browser des Agents direkt erreichbar.
  def cid_placeholder_html(html, attachments)
    Array(attachments).each do |a|
      html = html.gsub(%r{src="[^"]*/attachments/download/#{a.id}(?:/[^"]*)?"}i, "src=\"tr-inline-cid-#{a.id}\"")
    end
    html
  end

  # Baut die HTML-Vorschau der vollstaendigen Mail direkt als String (keine
  # separate Partial-Datei noetig, die einen Server-/App-Neustart erfordern
  # koennte, bevor Rails neue View-Dateien in Plugin-Verzeichnissen aufgreift).
  def email_preview_html(from:, to:, cc:, bcc:, subject:, body_html:, attachment_names: [])
    rows = +'<div class="tr-email-preview-headers">'
    rows << "<p><strong>#{ERB::Util.h(l(:field_from, default: 'Von'))}:</strong> #{ERB::Util.h(from)}</p>"
    rows << "<p><strong>#{ERB::Util.h(l(:field_mail_to, default: 'An'))}:</strong> #{ERB::Util.h(to)}</p>"
    rows << "<p><strong>CC:</strong> #{ERB::Util.h(cc)}</p>" if cc.present?
    rows << "<p><strong>BCC:</strong> #{ERB::Util.h(bcc)}</p>" if bcc.present?
    rows << "<p><strong>#{ERB::Util.h(l(:field_subject, default: 'Betreff'))}:</strong> #{ERB::Util.h(subject)}</p>"
    if attachment_names.any?
      label = ERB::Util.h(l(:label_attachment_plural, default: 'Anhaenge'))
      list  = attachment_names.map { |n| "<li>#{ERB::Util.h(n)}</li>" }.join
      rows << "<p><strong>#{label}:</strong></p><ul class=\"tr-email-preview-attachments\">#{list}</ul>"
    end
    rows << '</div>'
    (rows + '<div class="tr-email-preview-body wiki">' + body_html.to_s + '</div>').html_safe
  end

  # ---- Textbausteine ------------------------------------------------------
  def canned_dir
    custom = plugin_setting('canned_dir').strip
    return custom if custom.present? && File.directory?(custom)
    File.join(Redmine::Plugin.find(:redmine_ticket_reply).directory, 'canned')
  rescue StandardError
    nil
  end

  def canned_responses
    dir = canned_dir
    return [] unless dir && File.directory?(dir)
    Dir.glob(File.join(dir, '*.{txt,md}')).sort.filter_map do |path|
      raw = (File.read(path, encoding: 'UTF-8') rescue nil)
      next unless raw
      label = File.basename(path, '.*').sub(/\A\d+[_-]/, '').tr('_', ' ')
      subject = nil
      body    = raw
      if raw =~ /\A\s*(?:Betreff|Subject):\s*(.+?)\r?\n(.*)\z/im
        subject = Regexp.last_match(1).strip
        body    = Regexp.last_match(2)
      end
      { label: label,
        subject: (subject ? substitute(subject, include_signature: false) : nil),
        body: substitute(body.strip, include_signature: false) }
    end
  end

  # include_signature: false laesst {{signature}} unangetastet stehen, statt es
  # direkt aufzuloesen. Wird von canned_responses genutzt, damit der literale
  # Platzhalter im Textbaustein erhalten bleibt, bis das Formular abgeschickt wird -
  # nur so kann finalize_body() zuverlaessig erkennen, dass eine Signatur bewusst
  # platziert wurde, und das automatische Anhaengen sauber ueberspringen (siehe dort).
  def substitute(text, include_signature: true)
    map = {
      'id'               => @issue.id.to_s,
      'subject'          => @issue.subject.to_s,
      'status'           => @issue.status&.name.to_s,
      'author'           => @issue.author&.name.to_s,
      'author_firstname' => @issue.author&.firstname.to_s,
      'assignee'         => @issue.assigned_to&.name.to_s,
      'agent'            => User.current.firstname.to_s,
      'agent_name'       => User.current.name.to_s
    }
    map['signature'] = agent_signature if include_signature
    text.to_s.gsub(/\{\{\s*([a-z_]+)\s*\}\}/i) do |matched|
      key = Regexp.last_match(1).downcase
      if map.key?(key)
        map[key]
      elsif key == 'signature'
        matched # include_signature: false -> Platzhalter unveraendert lassen
      else
        ''
      end
    end
  end

  # ---- Signatur -----------------------------------------------------------
  def agent_signature
    field = plugin_setting('signature_field').strip
    sig   = nil
    if field.present?
      cf  = UserCustomField.find_by(name: field)
      sig = User.current.custom_field_value(cf) if cf
    end
    sig = sig.to_s.strip
    sig = plugin_setting('default_signature').to_s.strip if sig.blank?
    sig
  end

  def apply_signature(body)
    return body unless plugin_setting('auto_append_signature') == '1'
    sig = agent_signature
    return body if sig.blank? || body.include?(sig)
    "#{body.rstrip}\n\n#{sig}"
  end

  # Ersetzt Platzhalter und haengt bei Bedarf die Signatur an - in dieser Reihenfolge,
  # damit beides garantiert konsistent ist (kein doppeltes Signatur-Anhaengen).
  #
  # Bug (behoben): Wurde ein Textbaustein mit {{signature}} genutzt, war die Signatur
  # zum Zeitpunkt von apply_signature() bereits eingesetzt (canned_responses loest
  # Platzhalter schon beim Laden der Vorlage auf); apply_signature() sollte das per
  # body.include?(sig) erkennen und ueberspringen, tat es aber nicht zuverlaessig
  # (z. B. bei abweichenden Leerzeichen zwischen den beiden Aufloesungszeitpunkten) -
  # Ergebnis: Signatur zweimal in Vorschau/Mail. Statt auf einen fehleranfaelligen
  # Text-Abgleich zu vertrauen, wird jetzt VOR der Aufloesung geprueft, ob der
  # Rohtext {{signature}} explizit enthaelt; wenn ja, hat der Verfasser die Signatur
  # bewusst platziert und das automatische Anhaengen wird komplett uebersprungen.
  def finalize_body(raw_body)
    explicit_signature = raw_body.to_s.match?(/\{\{\s*signature\s*\}\}/i)
    body = substitute(raw_body)
    body = apply_signature(body) unless explicit_signature
    body
  end

  # ---- Datei-Uploads (nur fuer die Mail, kein Ticket-Attachment) -----------
  # Liest hochgeladene Dateien ein und respektiert das globale Redmine-Limit
  # (Setting.attachment_max_size, in KB; 0 = unbegrenzt).
  # Frueher wurden neue Uploads NUR der Mail beigefuegt, nie am Ticket gespeichert
  # (der urspruengliche Hinweistext im Formular sagte das sogar explizit) - fuer
  # "Beweis-Mails" ist das nicht tragbar: ein Anhang, der nur in der versendeten
  # Mail existiert, ist im Ticket nicht mehr nachvollziehbar/rekonstruierbar. Jetzt
  # werden neue Uploads als echte Redmine-Attachments direkt am Ticket gespeichert
  # (Rueckgabewert kann wie @issue.attachments-Eintraege behandelt werden - fuer
  # den Mailversand wird .diskfile gelesen, siehe TicketReplyMailer).
  #
  # Wird bewusst erst NACH allen Validierungen in #create aufgerufen (nicht vorher):
  # sonst wuerde bei einem fehlgeschlagenen Versand (z. B. ungueltige Adresse) trotzdem
  # schon eine Datei am Ticket haengen bleiben, obwohl gar keine Mail rausging.
  def create_and_attach_uploads(list)
    max_bytes = Setting.attachment_max_size.to_i * 1024
    Array(list).filter_map do |f|
      next unless f.respond_to?(:read) && f.respond_to?(:original_filename)
      name = File.basename(f.original_filename.to_s)
      next if name.blank?
      if max_bytes.positive? && f.size.to_i > max_bytes
        Rails.logger.warn("[TicketReply] Upload #{name} uebersteigt Limit (#{f.size} > #{max_bytes}), uebersprungen")
        next
      end
      a = Attachment.new(file: f)
      a.author    = User.current
      a.container = @issue
      a.save ? a : nil
    rescue StandardError => e
      Rails.logger.warn("[TicketReply] Upload #{name} konnte nicht gespeichert werden: #{e.class}: #{e.message}")
      nil
    end
  end

  # ---- Letzte Journal-Eintraege (read-only unter dem Formular) -------------
  def journal_preview_count
    n = plugin_setting('journal_preview_count').to_i
    n.between?(1, 10) ? n : 1
  end

  # Neueste zuerst. Nur Eintraege mit Notiz; private Notizen nur, wenn der
  # Benutzer sie auch im Ticket sehen darf.
  def recent_journals
    journals = @issue.journals.select { |j| j.notes.present? }
    unless User.current.allowed_to?(:view_private_notes, @project)
      journals = journals.reject(&:private_notes?)
    end
    journals.sort_by(&:created_on).last(journal_preview_count).reverse
  end

  # ---- Verlauf ------------------------------------------------------------
  def build_history_text
    out = []
    out << "Verlauf zu Vorgang ##{@issue.id}: #{@issue.subject}"
    out << ('=' * 60)
    out << ''
    out << "#{user_name(@issue.author)} am #{ts(@issue.created_on)} (Beschreibung):"
    out << @issue.description.to_s.strip
    out << ''
    @issue.journals.sort_by(&:created_on).each do |j|
      next if j.private_notes?
      next if j.notes.blank?
      out << ('-' * 60)
      out << "#{user_name(j.user)} am #{ts(j.created_on)}:"
      out << j.notes.to_s.strip
      out << ''
    end
    out.join("\n")
  end

  def user_name(u)
    u ? u.name : 'Unbekannt'
  end

  def ts(time)
    time ? time.localtime.strftime('%d.%m.%Y %H:%M') : ''
  end

  # ---- Notiz + Abschluss --------------------------------------------------
  def build_send_note(files, history_attached, closing)
    note = +"_E-Mail gesendet_ (Vorlage: #{@template})\n\n"
    note << "**An:** #{@to}\n"
    note << "**CC:** #{@cc}\n"   if @cc.present?
    note << "**BCC:** #{@bcc}\n" if @bcc.present?
    names = files.map(&:filename)
    note << "**Anhaenge:** #{names.join(', ')}\n" if names.any?
    note << "**Verlauf angehaengt:** ja\n" if history_attached
    note << "\n#{@body}"
    note
  end

  # Ziel-Status zum Schliessen: konfigurierter Name, sonst erster erlaubter
  # geschlossener Status laut Workflow.
  def target_close_status
    allowed = @issue.new_statuses_allowed_to(User.current)
    name    = plugin_setting('close_status').strip
    if name.present?
      return allowed.detect { |s| s.name == name } || IssueStatus.find_by(name: name)
    end
    allowed.detect(&:is_closed?) || IssueStatus.where(is_closed: true).order(:position).first
  end

  # Notiz schreiben und ggf. schliessen. Schlaegt das Schliessen fehl (z. B. weil
  # das Ticket durch Abhaengigkeiten blockiert ist), bleibt die Notiz erhalten und
  # der Grund wird zurueckgegeben. Gibt [closed?, fehler_oder_nil] zurueck.
  def finalize_issue(note, close, inline_attachments = [])
    status      = nil
    close_error = nil

    if close
      status = target_close_status
      if status.nil?
        close_error = l(:warning_no_close_status, default: 'kein geschlossener Status gefunden')
      elsif !@issue.new_statuses_allowed_to(User.current).include?(status)
        close_error = l(:warning_close_not_allowed, default: 'Statuswechsel nicht erlaubt') + ": #{status.name}"
        status = nil
      end
    end

    journal = @issue.init_journal(User.current, note)
    journal.notify = false
    @issue.status_id = status.id if status
    attach_inline_images(inline_attachments)

    if @issue.save
      [(close && !status.nil? && close_error.nil?), close_error]
    else
      errs = @issue.errors.full_messages.join('; ')
      # Statuswechsel verwerfen, Notiz dennoch sichern
      @issue.reload
      j = @issue.init_journal(User.current, note)
      j.notify = false
      attach_inline_images(inline_attachments)
      @issue.save
      [false, close_error || errs]
    end
  rescue StandardError => e
    Rails.logger.error("[TicketReply] finalize: #{e.class}: #{e.message}")
    [false, e.message]
  end

  # Haengt die per Drag&Drop im Editor hochgeladenen (bislang "unattached")
  # Bilder tatsaechlich am Ticket an, waehrend die Notiz gespeichert wird - sie
  # erscheinen dadurch als echter Anhang im Journal-Eintrag und werden nicht
  # vom Redmine-internen Aufraeumjob fuer verwaiste Attachments geloescht (der
  # entfernt unattached Attachments nach kurzer Zeit automatisch).
  def attach_inline_images(inline_attachments)
    Array(inline_attachments).each do |a|
      next if a.container_id.present? # bei einem Retry (siehe oben) schon angehaengt
      a.container = @issue
      a.author  ||= User.current
      a.save
    rescue StandardError => e
      Rails.logger.warn("[TicketReply] Inline-Bild #{a.filename} konnte nicht am Ticket angehaengt werden: #{e.class}: #{e.message}")
    end
  end
end

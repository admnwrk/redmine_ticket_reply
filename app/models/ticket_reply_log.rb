require 'logger'

# Versandprotokoll fuer per Plugin gesendete Mails. Sichtbar nur fuer
# Redmine-Admins (Administration -> Mail-Protokoll). BCC-Empfaenger werden
# nicht namentlich gespeichert, nur ihre Anzahl.
class TicketReplyLog < ActiveRecord::Base
  belongs_to :issue, optional: true
  belongs_to :user,  optional: true

  DEFAULT_RETENTION_DAYS = 90
  MAX_RETENTION_DAYS     = 180

  # Aufbewahrung in Tagen laut Plugin-Einstellung, begrenzt auf 1..180.
  def self.retention_days
    n = Setting.plugin_redmine_ticket_reply['log_retention_days'].to_i
    n = DEFAULT_RETENTION_DAYS if n <= 0
    [n, MAX_RETENTION_DAYS].min
  end

  # Loescht Eintraege, die aelter als die Aufbewahrungsfrist sind.
  def self.purge_expired!
    where('sent_at < ?', retention_days.days.ago).delete_all
  end

  # Legt einen Eintrag an, schreibt die Zeile zusaetzlich nach
  # log/ticket_reply.log und raeumt abgelaufene Eintraege auf.
  # Fehler hier duerfen den Versand nie stoeren, deshalb best effort.
  def self.record!(attrs)
    entry = create!(attrs.merge(sent_at: Time.now))
    file_logger.info(entry.to_line)
    purge_expired!
    entry
  rescue StandardError => e
    Rails.logger.error("[TicketReply] Versandprotokoll fehlgeschlagen: #{e.class}: #{e.message}")
    nil
  end

  def self.file_logger
    @file_logger ||= Logger.new(Rails.root.join('log', 'ticket_reply.log').to_s).tap do |l|
      l.formatter = proc { |_sev, _time, _prog, msg| "#{msg}\n" }
    end
  end

  def sent?
    status == 'sent'
  end

  # Empfaengerliste: An und CC namentlich, BCC nur als Anzahl.
  def recipients_text
    list = [mail_to, mail_cc].map(&:to_s).map(&:strip).reject(&:empty?).join(', ')
    list = "#{list}, " unless list.empty? || bcc_count.to_i.zero?
    list += "#{bcc_count} BCC-Empfänger" if bcc_count.to_i > 0
    list
  end

  # "<Datum>-<Uhrzeit>: Mail von <absender> an <empfaenger> mit Betreff: <betreff> versandt."
  def to_line(time = sent_at)
    stamp = time.strftime('%Y-%m-%d-%H:%M:%S')
    result = sent? ? 'versandt' : "NICHT versandt (Fehler: #{error_class})"
    "#{stamp}: Mail von #{mail_from} an #{recipients_text} mit Betreff: #{subject} #{result}."
  end
end

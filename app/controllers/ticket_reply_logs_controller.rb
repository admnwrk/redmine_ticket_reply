# Administration -> Mail-Protokoll. Nur fuer Redmine-Admins.
class TicketReplyLogsController < ApplicationController
  layout 'admin'
  self.main_menu = false if respond_to?(:main_menu=)

  before_action :require_admin

  def index
    TicketReplyLog.purge_expired!

    scope = TicketReplyLog.order(sent_at: :desc)

    @from = parse_date(params[:from])
    @to   = parse_date(params[:to])
    scope = scope.where('sent_at >= ?', @from.beginning_of_day) if @from
    scope = scope.where('sent_at <= ?', @to.end_of_day)         if @to

    @issue_id = params[:issue_id].to_s.delete('#').strip
    scope = scope.where(issue_id: @issue_id.to_i) if @issue_id =~ /\A\d+\z/

    @address = params[:address].to_s.strip
    if @address.present?
      pattern = "%#{TicketReplyLog.sanitize_sql_like(@address.downcase)}%"
      scope = scope.where('LOWER(mail_from) LIKE :p OR LOWER(mail_to) LIKE :p OR LOWER(mail_cc) LIKE :p', p: pattern)
    end

    @log_count = scope.count
    @log_pages = Paginator.new(@log_count, per_page_option, params['page'])
    @logs      = scope.includes(:issue, :user).offset(@log_pages.offset).limit(@log_pages.per_page).to_a
    @retention_days = TicketReplyLog.retention_days
  end

  private

  def parse_date(value)
    Date.parse(value.to_s) if value.present?
  rescue ArgumentError
    nil
  end
end

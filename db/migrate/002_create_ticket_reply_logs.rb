class CreateTicketReplyLogs < ActiveRecord::Migration[5.2]
  def change
    create_table :ticket_reply_logs do |t|
      t.datetime :sent_at,    null: false
      t.integer  :issue_id
      t.integer  :user_id
      t.string   :mail_from
      t.text     :mail_to
      t.text     :mail_cc
      t.integer  :bcc_count,  null: false, default: 0
      t.text     :subject
      t.string   :message_id
      t.string   :status,     null: false, default: 'sent'   # 'sent' | 'failed'
      t.string   :error_class
    end
    add_index :ticket_reply_logs, :sent_at
    add_index :ticket_reply_logs, :issue_id
  end
end

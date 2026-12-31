# frozen_string_literal: true

module LLM
  class ReplyJob < ApplicationJob
    # Context window holds between CONTEXT_MIN_MESSAGES and (CONTEXT_MIN_MESSAGES + CONTEXT_STEP - 1)
    # messages (fewer if they don't fit the self-hosted model's context, see `fit_to_context`). Its start only
    # moves every CONTEXT_STEP messages, so the prompt prefix stays identical between replies and the LLM
    # server can reuse its cached context.
    CONTEXT_MIN_MESSAGES = 300
    CONTEXT_STEP = 100
    # Room to leave in the self-hosted model's context (`num_ctx`) for the system prompt (~1.1k tokens),
    # thinking, the reply, and any message being replied to from outside the window
    CONTEXT_RESERVED_TOKENS = 4096

    # Max length of the quote shown in `reply_to` for replies to this bot's messages
    REPLY_QUOTE_LENGTH = 50

    # Albums arrive as separate messages, the caption (which may mention the bot) usually on the first,
    # so the rest may still be on their way
    ALBUM_WAIT = 2 # seconds

    # For models with `split_replies: true`
    MAX_SPLIT_MESSAGES = 3
    MAX_SPLIT_LINE_LENGTH = 200
    MIN_SPLIT_LINE_WORDS = 2
    SPLIT_MESSAGE_DELAY = 1 # seconds between messages
    LIST_ITEM = /\A([-*•]|\d+[.)])\s/

    discard_on(FuckyWuckies::ReplyJobFailure) do |_job, error|
      raise error
    end

    def perform(db_chat, serialized_message)
      @db_chat = db_chat
      api_message = TelegramTools.deserialize_api_message(serialized_message)
      db_message = @db_chat.messages.find_by(api_id: api_message.message_id)

      LLMProgress.track(@db_chat, label: 'a reply', reply_to: db_message,
                                  requester: db_message.user.api_id) do |progress|
        # Messages sent before bot was mentioned, plus the message which mentioned the bot
        window = [*past_messages(db_message), *rest_of_album(db_message), db_message].uniq
        look_at_images([*window, out_of_window_reply_target(window, api_message)], progress)
        window = fit_to_context(window)
        reply_target = out_of_window_reply_target(window, api_message)

        completion = llm_generate_reply(window, reply_target, progress)
        output_messages = completion.split_replies ? split_reply(completion.text) : [completion.text]
        # Reply replaces the progress message (if shown)
        send_output_messages(output_messages, reply_to: db_message, replace_message_id: progress.handover)
      end
    rescue Faraday::Error => e
      raise FuckyWuckies::ReplyJobFailure.new(
        severity: Logger::Severity::ERROR,
        db_chat: @db_chat
      ), 'Error generating reply to message: ' \
         "chat api_id=#{db_chat.id} title=#{db_chat.title}", cause: e
    end

    # Chat history as alternating turns: other users' messages in `user` turns, one per line like
    # `#123 Name (@username) [photo: a dog] replying to #122: text`, and this bot's own messages as `assistant`
    # turns. Every message must render identically between replies (to keep the prompt prefix cacheable),
    # so this only depends on the DB contents of `window` -- except for `extra_reply_target`.
    def conversation(window, extra_reply_target = nil)
      turns = order_for_conversation(window).chunk_while { |a, b| a.from_this_bot? == b.from_this_bot? }

      turns.flat_map do |turn_messages|
        if turn_messages.first.from_this_bot?
          [{ role: 'assistant', content: turn_messages.map(&:text).join("\n") }]
        else
          user_turn(window, turn_messages, (extra_reply_target if turn_messages.last == window.last))
        end
      end
    end

    private

    # One message, unless there are photos: Ollama puts a message's images before all of its text (so models
    # can't tell which line each goes with), so each line with a photo starts a new message, with its photo.
    def user_turn(window, turn_messages, extra_reply_target)
      entries = turn_messages.map { |m| db_message_entry(window, m) }
      if extra_reply_target
        # Insert message being replied to above the last message
        entries.insert(-2, reply_target_entry(window, extra_reply_target))
        entries.last[:reply_to] = "##{entries[-2][:id]}"
      end

      entries.slice_before { |e| e[:image] }.map do |chunk|
        content = chunk.map { |e| LLMTools.chat_log_line(**e.except(:image)) }.join("\n")
        { role: 'user', content:, images: ([chunk.first[:image]] if chunk.first[:image]) }.compact
      end
    end

    def past_messages(db_message)
      # Telegram dates have 1s resolution, so tie-break messages from the same second by DB insertion order
      scope = @db_chat.messages.where(
        'messages.date < :date OR (messages.date = :date AND messages.id < :id)',
        date: db_message.date, id: db_message.id
      )
      offset = [((scope.count - CONTEXT_MIN_MESSAGES) / CONTEXT_STEP) * CONTEXT_STEP, 0].max

      with_associations(scope).order(:date, :id).offset(offset).to_a
    end

    # Drops the oldest messages, CONTEXT_STEP at a time like `past_messages` (so the window's start still only
    # moves every so often), until the prompt should fit the self-hosted model's context. Otherwise Ollama would
    # fail, or drop messages itself (see LocalInferenceApi#chat_request_body). Leaves out any message being replied
    # to from outside the window, which changes every reply, so it can't make the start move back and forth.
    def fit_to_context(window)
      num_ctx = LocalInferenceApi.config&.request_params&.dig(:options, :num_ctx)
      return window unless num_ctx

      budget = num_ctx - CONTEXT_RESERVED_TOKENS
      while window.size > CONTEXT_STEP && LLMTools.estimate_tokens(conversation(window)) > budget
        window = window.drop(CONTEXT_STEP)
      end
      window
    end

    def rest_of_album(db_message)
      return [] if db_message.media_group_id.blank?

      sleep ALBUM_WAIT
      with_associations(@db_chat.messages.where(media_group_id: db_message.media_group_id).where.not(id: db_message.id))
        .order(:date, :id).to_a
    end

    # Preloaded with separate queries: eager loading these all in one JOIN gives messages replied to the
    # user of the reply instead of their own, when the reply is itself replied to within the same window
    def with_associations(scope)
      scope.preload(:user, :image, reply_to_message: :user)
    end

    # Waits for descriptions of images in the prompt, so messages render the same in this and later prompts
    # (keeping them cacheable). Only worth it when the self-hosted model, which also sees photos, is up.
    def look_at_images(messages, progress)
      return unless @db_chat.vision_enabled? && LocalInferenceApi.available_model.present? && LocalInferenceApi.vision?

      pending_ids = ImageDescriptions.request(messages)
      return if pending_ids.empty?

      progress.viewing_images(pending_ids.size)
      ImageDescriptions.wait_for(pending_ids) { |left| progress.images_left(left) }
      messages.grep(Message).each { |m| m.reload if pending_ids.include?(m.id) }
    end

    def llm_generate_reply(window, reply_target, progress)
      # Callable: the prompt depends on which model ends up generating the reply
      system_prompt = lambda do |provider|
        "#{LLMTools.reply_prompt(provider)}\nChatroom title: #{@db_chat.title}".tap do |prompt|
          TelegramTools.logger.debug("### System prompt (#{provider.model}):\n#{prompt}")
        end
      end
      messages = conversation(window, reply_target)

      log = messages.map { |m| "[#{m[:role]}#{' +image' if m[:images]}]\n#{m[:content]}" }.join("\n")
      TelegramTools.logger.debug("\n##### Reply to message:\n### Messages:\n#{log}")

      output = LLMTools.chat_completion(system_prompt:, messages:, progress:)

      if output.text.blank?
        raise FuckyWuckies::ReplyJobFailure.new(
          severity: Logger::Severity::ERROR,
          db_chat: @db_chat
        ), 'Blank LLM output generating reply to message: ' \
           "chat api_id=#{@db_chat.id} title=#{@db_chat.title}"
      end

      output
    end

    # Bot replies go directly after the message they replied to, rather than by date:
    # the bot hadn't seen messages sent while it was generating, and this keeps the
    # previous prompt + reply an exact prefix of the next prompt.
    def order_for_conversation(window)
      replies, others = window.partition { |m| m.from_this_bot? && window.include?(m.reply_to_message) }
      replies_by_target = replies.group_by(&:reply_to_message)

      others.flat_map { |m| [m, *replies_by_target[m]] }
    end

    # If the message being replied to isn't within the window, it needs to be copied into the prompt: from the
    # DB if it's older than the window, otherwise from the API message, as it may not be in the DB at all (the
    # nightly purge deletes messages older than 2 days, and ones sent while the bot wasn't around were never
    # stored). Not needed for replies to this bot's messages, which are quoted in `replying to you ("...")`.
    def out_of_window_reply_target(window, api_message)
      return if api_message&.reply_to_message.blank?

      stored = window.last.reply_to_message
      return if stored && (stored.from_this_bot? || window.include?(stored))

      stored || api_message.reply_to_message
    end

    def reply_target_entry(window, message)
      message.is_a?(Message) ? db_message_entry(window, message) : api_message_entry(message)
    end

    def db_message_entry(window, message)
      image = prompt_image(message)
      entry = {
        id: message.api_id,
        user: "#{message.user.first_name} (@#{message.user.username})",
        text: message.text,
        attachment: db_attachment_label(message, image),
        image:
      }

      reply_to = message.reply_to_message
      if reply_to&.from_this_bot?
        # Bot's own messages are assistant turns with no visible id, so quote which one instead
        entry[:reply_to] = %(you ("#{reply_to.text.to_s.squish.truncate(REPLY_QUOTE_LENGTH, separator: ' ')}"))
      elsif window.include?(reply_to)
        entry[:reply_to] = "##{reply_to.api_id}"
      end
      entry
    end

    # Images that should've been described, but that the model gets neither a description of nor the image itself
    # (e.g. downloading it failed), are marked as such, so the model doesn't pretend to see them
    def db_attachment_label(message, image)
      return message.attachment_label if message.image_status.nil? || message.image_description || image

      "#{message.attachment_type} (couldn't load it)"
    end

    # Photos (and images sent as files) are shown to models with vision (see LLMTools.chat_completion),
    # the rest only described
    def prompt_image(message)
      return unless @db_chat.vision_enabled? && message.image

      Base64.strict_encode64(message.image.data)
    end

    def api_message_entry(message)
      image = api_message_image(message)
      couldnt_load = @db_chat.vision_enabled? && message.image_file_id.present? && image.nil?
      entry = {
        id: message.message_id,
        user: "#{message.from.first_name} (@#{message.from.username})",
        text: message.text,
        attachment: couldnt_load ? "#{message.attachment_type} (couldn't load it)" : message.attachment_type,
        image:
      }

      entry[:reply_to] = "##{message.reply_to_message.message_id}" if message.reply_to_message.present?
      entry
    end

    # Image of a message not in the DB (so not described), which only goes in this prompt
    def api_message_image(message)
      return unless @db_chat.vision_enabled? && message.image_file_id.present?

      data = TelegramTools.download_file(message.image_file_id)
      # Same as LLM::DescribeImageJob#download: only photos are guaranteed JPEGs the server can decode
      data = TelegramTools.compress_image(data) unless message.attachment_type == 'photo'
      Base64.strict_encode64(data)
    rescue Telegram::Bot::Error, Vips::Error => e
      TelegramTools.logger.warn("Leaving image out of reply prompt: #{e.message}")
      nil
    end

    # Sends each line as a separate message, like a human double/triple-texting.
    # Longer or list-like output stays in one message.
    def split_reply(text) # rubocop:disable Metrics/CyclomaticComplexity
      lines = text.lines.map(&:strip).compact_blank
      return [text] if lines.size > MAX_SPLIT_MESSAGES ||
                       lines.any? { |line| line.length > MAX_SPLIT_LINE_LENGTH || line.match?(LIST_ITEM) }
      # Models trained on texting often break one thought across lines ("document\neverything"),
      # which would be sent as fragments, so those are joined back into one line
      return [lines.join(' ')] if lines.any? { |line| line.split.size < MIN_SPLIT_LINE_WORDS }

      lines
    end

    # First message replies to the mention, any others follow it like a human double-texting.
    # All are stored as replies to the mention, so they're grouped together in future prompts.
    def send_output_messages(texts, reply_to:, replace_message_id: nil)
      texts.each_with_index do |text, i|
        sleep SPLIT_MESSAGE_DELAY if i.positive?
        send_output_message(text, reply_to:, telegram_reply: i.zero?,
                                  replace_message_id: (replace_message_id if i.zero?))
      end
    end

    def send_output_message(text, reply_to:, telegram_reply:, replace_message_id: nil)
      params = { protect_content: false, disable_notification: true } # bot is chatty enough already
      params[:reply_parameters] = { message_id: reply_to.api_id, allow_sending_without_reply: true } if telegram_reply

      TelegramTools.send_bot_message(@db_chat, text, reply_to:, replace_message_id:, **params)
    end
  end
end

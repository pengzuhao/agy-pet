package voice

import "testing"

func TestEvaluateChatAddresseeRealRoomScenarios(t *testing.T) {
	baseCtx := AddresseeContext{
		PackSelfName:      "大肥鱼",
		PackName:          "大肥鱼",
		WakeAliases:       []string{"大肥鱼", "小宠物", "桌宠"},
		UserNickname:      "主人",
		GuestBypass:       true,
		LastAssistantText: "哇，还是主人心疼我！那我今晚就再多干两大碗，把小肚皮吃得暖烘烘的。",
		LastTurnRecent:    true,
	}

	t.Run("direct pet address allowed", func(t *testing.T) {
		dec := EvaluateChatAddressee("大肥鱼，你要不叫大肥鱼吧？飞飞行的飞，不然想着你太胖了。", baseCtx)
		if dec.Action != AddresseeAllow || dec.Reason != "direct_pet_address" {
			t.Fatalf("expected allow/direct_pet_address, got %+v", dec)
		}
	})

	t.Run("third-person explanation about pet ignored before LLM", func(t *testing.T) {
		dec := EvaluateChatAddressee("哪有大肥鱼啊？就是我老爸电脑上面的。哎，你是你你嘴唇吃的巧克力。", baseCtx)
		if dec.Action != AddresseeIgnore || dec.Reason != "bystander_third_person_pet" {
			t.Fatalf("expected ignore/bystander_third_person_pet, got %+v", dec)
		}
	})

	t.Run("mixed bystander chatter + explicit pet address trims to pet clause", func(t *testing.T) {
		utterance := "哪有大肥鱼啊？就是我老爸电脑上面的。哎，你是你你嘴唇吃的巧克力。那面条都买了没？那一碗面条吃完了没有？吃完了，吃的就走。大肥鱼，你要不今天多干几碗饭吧？不然，不然今天睡觉冷了可不行啊，冻感冒了更不行。"
		dec := EvaluateChatAddressee(utterance, baseCtx)
		if dec.Action != AddresseeAllow || !dec.Trimmed {
			t.Fatalf("expected allow+trimmed, got %+v", dec)
		}
		if dec.CleanedText != "大肥鱼，你要不今天多干几碗饭吧？不然，不然今天睡觉冷了可不行啊，冻感冒了更不行。" {
			t.Fatalf("unexpected cleaned text: %q", dec.CleanedText)
		}
	})

	t.Run("grandma phone call ignored before LLM", func(t *testing.T) {
		dec := EvaluateChatAddressee("小飞鱼会飞。等等，我先和我姥姥打个电话。", baseCtx)
		if dec.Action != AddresseeIgnore || dec.Reason != "bystander_phone_call" {
			t.Fatalf("expected ignore/bystander_phone_call, got %+v", dec)
		}
	})

	t.Run("family video call and messaging chatter ignored before LLM", func(t *testing.T) {
		utterance := "还不流泡泡吧？泡你这碗里面的，大白米饭，绝对又有又有。你你给他说：“我发一个信息，我看谁发信息了。”啊。你给爸爸聊视频，我发个信息。哦，老二发信息。嗯，我给人家语音一下。好的，拜拜。我关一下，等会再给你们两个视频。好的。"
		dec := EvaluateChatAddressee(utterance, baseCtx)
		if dec.Action != AddresseeIgnore || dec.Reason != "bystander_phone_call" {
			t.Fatalf("expected ignore/bystander_phone_call, got %+v", dec)
		}
	})

	t.Run("natural multi-turn follow-up without pet name stays eligible", func(t *testing.T) {
		utterance := "呃，那我倒是知道，但是我家里还有干着呢。你要不，你要不要吃鸡蛋炒米饭，或者是干着炒米饭，干着水泡米饭好吃吗？然后你再吃个大米饭不就好啊？"
		dec := EvaluateChatAddressee(utterance, baseCtx)
		if dec.Action == AddresseeIgnore {
			t.Fatalf("must not drop genuine multi-turn food follow-up, got %+v", dec)
		}
	})

	t.Run("direct pet address with leading filler allowed", func(t *testing.T) {
		utterance := "我还大肥鱼，你会不会唱唱歌跳舞？反正我是不会。但是我我会练跆拳道，也会练钢。"
		dec := EvaluateChatAddressee(utterance, baseCtx)
		if dec.Action != AddresseeAllow {
			t.Fatalf("expected allow, got %+v", dec)
		}
	})

	t.Run("interrupted continuation allowed", func(t *testing.T) {
		ctx := baseCtx
		ctx.LastTurnInterrupted = true
		dec := EvaluateChatAddressee("没事，你说。", ctx)
		if dec.Action != AddresseeAllow || dec.Reason != "interrupted_continuation" {
			t.Fatalf("expected allow/interrupted_continuation, got %+v", dec)
		}
	})

	t.Run("self-contained two-person QA ignored", func(t *testing.T) {
		dec := EvaluateChatAddressee("那一碗面条吃完了没有？吃完了，吃的就走。", baseCtx)
		if dec.Action != AddresseeIgnore || dec.Reason != "bystander_self_qa" {
			t.Fatalf("expected ignore/bystander_self_qa, got %+v", dec)
		}
	})

	t.Run("multi-speaker acoustic clip without pet address or topic overlap ignored", func(t *testing.T) {
		ctx := baseCtx
		ctx.MultiSpeakerDetected = true
		ctx.DistinctSpeakers = 2
		dec := EvaluateChatAddressee("知道小飞鱼直播，我我反正知道，明天去公园玩吧。", ctx)
		if dec.Action != AddresseeIgnore || dec.Reason != "bystander_multi_speaker" {
			t.Fatalf("expected ignore/bystander_multi_speaker, got %+v", dec)
		}
	})

	t.Run("explicit help request about family is NOT dropped", func(t *testing.T) {
		dec := EvaluateChatAddressee("帮我给妈妈写一段生日祝福", baseCtx)
		if dec.Action == AddresseeIgnore {
			t.Fatalf("must not drop explicit pet help request, got %+v", dec)
		}
	})

	t.Run("returning after finishing a phone call is NOT dropped", func(t *testing.T) {
		dec := EvaluateChatAddressee("我刚打完电话回来，继续看看刚才的代码报错", baseCtx)
		if dec.Action == AddresseeIgnore {
			t.Fatalf("must not drop post-call return utterance, got %+v", dec)
		}
	})
}

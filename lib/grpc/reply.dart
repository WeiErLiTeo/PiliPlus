import 'package:PiliPlus/common/constants.dart';
import 'package:PiliPlus/grpc/bilibili/main/community/reply/v1.pb.dart';
import 'package:PiliPlus/grpc/bilibili/pagination.pb.dart';
import 'package:PiliPlus/grpc/grpc_req.dart';
import 'package:PiliPlus/grpc/url.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/models/common/reply/comment_ip_filter_mode.dart';
import 'package:PiliPlus/utils/comment_fish_filter.dart';
import 'package:PiliPlus/utils/global_data.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:fixnum/fixnum.dart';

abstract final class ReplyGrpc {
  static bool antiGoodsReply = Pref.antiGoodsReply;
  static var blockAtOnlyReply = Pref.blockAtOnlyReply;
  static var blockReplyAtCount = Pref.blockReplyAtCount;
  static bool enableBanWordForReply = Pref.enableBanWordForReply;
  static RegExp replyRegExp = RegExp(
    Pref.banWordForReply,
    caseSensitive: false,
  );
  static bool enableFilter =
      enableBanWordForReply && replyRegExp.pattern.isNotEmpty;
  static CommentIpFilterMode commentWordFilterMode = Pref.commentWordFilterMode;
  static Set<int> targetUpMidsForWord = Pref.targetUpMidsForWordFilter;
  static bool enableBanIpForReply = Pref.enableBanIpForReply;
  static RegExp replyIpRegExp = RegExp(
    Pref.banIpForReply,
    caseSensitive: false,
  );
  static bool enableIpFilter =
      enableBanIpForReply && replyIpRegExp.pattern.isNotEmpty;
  static CommentIpFilterMode commentIpFilterMode = Pref.commentIpFilterMode;
  static Set<int> targetUpMids = Pref.targetUpMidsForIpFilter;

  // static Future replyInfo({required int rpid}) {
  //   return _request(
  //     GrpcUrl.replyInfo,
  //     ReplyInfoReq(rpid: Int64(rpid)),
  //     ReplyInfoReply.fromBuffer,
  //     onSuccess: (response) => response.reply,
  //   );
  // }

  static bool _hasGoods(Url url) =>
      url.hasExtra() &&
      (url.extra.goodsCmControl == Int64.ONE ||
          url.extra.hasGoodsItemId() ||
          url.extra.hasGoodsPrefetchedCache());

  // ref BiliRoamingX
  @pragma('vm:prefer-inline')
  static bool _needRemoveGoodGrpc(ReplyInfo reply) {
    return (reply.content.urls.isNotEmpty &&
            reply.content.urls.values.any(_hasGoods)) ||
        reply.content.message.contains(Constants.goodsUrlPrefix);
  }

  static bool _blockAtOnlyReply(ReplyInfo reply) {
    if (!blockAtOnlyReply) return false;

    final content = reply.content;
    final atNameToMid = content.atNameToMid;
    if (atNameToMid.isEmpty) return false;
    if (content.emotes.isNotEmpty || content.pictures.isNotEmpty) return false;

    final message = content.message;
    final length = message.length;

    int i = 0;

    if (reply.root != reply.parent) {
      i = message.indexOf(':') + 1;
      if (i <= 0) return false;
    }

    var hasAt = false;
    while (i < length) {
      var c = message.codeUnitAt(i);

      if (c case 0x20 /* ` ` */ || 0x0A /* `\n` */ ) {
        i++;
        continue;
      }

      if (c != 0x40 /* `@` */ ) return false;

      i++;
      final nameStart = i;

      while (i < length) {
        c = message.codeUnitAt(i);
        if (c case 0x20 || 0x40 || 0x0A) {
          break;
        }
        i++;
      }

      if (i == nameStart) return false;
      final name = message.substring(nameStart, i);
      if (!atNameToMid.containsKey(name)) return false;

      hasAt = true;
    }

    return hasAt;
  }

  static bool _blockReplyAtCount(ReplyInfo reply) {
    return blockReplyAtCount != null &&
        reply.content.atNameToMid.length >= blockReplyAtCount!;
  }

  static bool shouldFilterWordForUp(int? upMid) {
    if (!enableFilter) return false;
    final isTarget = upMid != null && targetUpMidsForWord.contains(upMid);
    if (commentWordFilterMode == CommentIpFilterMode.targetOnly) {
      // 模式 A：仅对我选中的博主视频开启过滤
      return isTarget;
    } else {
      // 模式 B：全站过滤，但我选中的博主豁免
      return !isTarget;
    }
  }

  static bool shouldFilterIpForUp(int? upMid) {
    if (!enableIpFilter) return false;
    final isTarget = upMid != null && targetUpMids.contains(upMid);
    if (commentIpFilterMode == CommentIpFilterMode.targetOnly) {
      // 模式 A：仅对我选中的博主视频开启过滤
      return isTarget;
    } else {
      // 模式 B：全站过滤，但我选中的博主豁免
      return !isTarget;
    }
  }

  static bool needRemoveGrpcWithUp(ReplyInfo reply, int? upMid) {
    if (GlobalData().blackMids.contains(reply.mid.toInt()) ||
        CommentFishFilter.shouldBlockReply(reply, upMid) ||
        _blockReplyAtCount(reply) ||
        _blockAtOnlyReply(reply) ||
        (antiGoodsReply && _needRemoveGoodGrpc(reply))) {
      return true;
    }
    if (shouldFilterWordForUp(upMid) &&
        replyRegExp.hasMatch(reply.content.message)) {
      return true;
    }
    if (shouldFilterIpForUp(upMid) && reply.replyControl.hasLocation()) {
      return replyIpRegExp.hasMatch(reply.replyControl.location);
    }
    return false;
  }

  static const int _maxTrackedBlockedReplyIds = 800;
  static final Set<Int64> _blockedReplyIds = <Int64>{};

  static void _trackBlockedReplyId(Int64 id) {
    if (id == Int64.ZERO) return;
    if (_blockedReplyIds.length >= _maxTrackedBlockedReplyIds) {
      _blockedReplyIds.remove(_blockedReplyIds.first);
    }
    _blockedReplyIds.add(id);
  }

  /// 过滤楼中楼：先执行常规屏蔽（含记录鱼号到待审池），再连带隐藏回复已屏蔽账号或已被隐藏评论的楼中楼
  static void _filterSubReplies(
    List<ReplyInfo> replies,
    int? upMid, {
    Map<Int64, ReplyInfo>? removed,
  }) {
    if (replies.isEmpty) return;

    // 1. 常规过滤（发评论者本人命中规则）
    replies.removeWhere((child) {
      final hit = needRemoveGrpcWithUp(child, upMid);
      if (hit) {
        _trackBlockedReplyId(child.id);
        if (removed != null) removed[child.id] = child;
      }
      return hit;
    });

    // 2. 连带隐藏：回复已屏蔽账号 / 回复刚刚被隐藏的父楼中楼（最多追踪 4 层套娃）
    final nativeBlackMids = GlobalData().blackMids;
    for (int pass = 0; pass < 4 && replies.isNotEmpty; pass++) {
      bool removedAny = false;
      replies.removeWhere((child) {
        if (upMid != null && child.mid.toInt() == upMid) return false;
        final isChildOfBlocked =
            child.root != Int64.ZERO &&
            child.parent != child.root &&
            _blockedReplyIds.contains(child.parent);
        final hit =
            isChildOfBlocked ||
            CommentFishFilter.isReplyingToBlockedTarget(
              child,
              upMid,
              nativeBlackMids: nativeBlackMids,
            );
        if (hit) {
          _trackBlockedReplyId(child.id);
          if (removed != null) removed[child.id] = child;
          removedAny = true;
        }
        return hit;
      });
      if (!removedAny) break;
    }
  }

  static bool needRemoveGrpc(ReplyInfo reply) {
    return needRemoveGrpcWithUp(reply, null);
  }

  static Future<LoadingState<MainListReply>> mainList({
    required int type,
    required int oid,
    Int64? rpid,
    required Mode mode,
    required String? offset,
    // Int64? cursorNext,
  }) async {
    final res = await GrpcReq.request(
      GrpcUrl.mainList,
      MainListReq(
        oid: Int64(oid),
        type: Int64(type),
        rpid: rpid,
        mode: mode,
        pagination: offset == null ? null : FeedPagination(offset: offset),
      ),
      MainListReply.fromBuffer,
    );
    if (res case Success(:final response)) {
      final upMid =
          response.hasSubjectControl() && response.subjectControl.hasUpMid()
              ? response.subjectControl.upMid.toInt()
              : null;

      // keyword & fish filter
      if (response.hasUpTop()) {
        final topReply = response.upTop;
        if (needRemoveGrpcWithUp(topReply, upMid)) {
          _trackBlockedReplyId(topReply.id);
          response.clearUpTop();
        } else {
          _filterSubReplies(topReply.replies, upMid);
        }
      }
      if (response.hasAdminTop() && needRemoveGrpcWithUp(response.adminTop, upMid)) {
        _trackBlockedReplyId(response.adminTop.id);
        response.clearAdminTop();
      }
      if (response.hasVoteTop() && needRemoveGrpcWithUp(response.voteTop, upMid)) {
        _trackBlockedReplyId(response.voteTop.id);
        response.clearVoteTop();
      }

      if (response.replies.isNotEmpty) {
        response.replies.removeWhere((item) {
          final hasMatch = needRemoveGrpcWithUp(item, upMid);
          if (hasMatch) {
            _trackBlockedReplyId(item.id);
          } else if (item.replies.isNotEmpty) {
            _filterSubReplies(item.replies, upMid);
          }
          return hasMatch;
        });
      }

      if (response.replies.isEmpty && !response.hasUpTop()) {
        final offset = response.paginationReply.nextOffset;
        if (offset.isNotEmpty && !response.cursor.isEnd) {
          return mainList(
            type: type,
            oid: oid,
            rpid: rpid,
            mode: mode,
            offset: offset,
          );
        }
      }
    }
    return res;
  }

  static Future<LoadingState<DetailListReply>> detailList({
    required int type,
    required int oid,
    required int root,
    required int rpid,
    required Mode mode,
    required String? offset,
    Map<Int64, ReplyInfo>? removed,
  }) async {
    final res = await GrpcReq.request(
      GrpcUrl.detailList,
      DetailListReq(
        oid: Int64(oid),
        type: Int64(type),
        root: Int64(root),
        rpid: Int64(rpid),
        scene: DetailListScene.REPLY,
        mode: mode,
        pagination: offset == null ? null : FeedPagination(offset: offset),
      ),
      DetailListReply.fromBuffer,
    );
    if (res case Success(:final response)) {
      final upMid =
          response.hasSubjectControl() && response.subjectControl.hasUpMid()
              ? response.subjectControl.upMid.toInt()
              : null;
      _filterSubReplies(response.root.replies, upMid, removed: removed);
    }
    return res;
  }

  static Future<LoadingState<FoldListResp>> foldList({
    required int type,
    required int oid,
    required FeedPagination pagination,
  }) async {
    final res = await GrpcReq.request(
      GrpcUrl.foldList,
      FoldListReq(
        oid: Int64(oid),
        type: Int64(type),
        pagination: pagination,
      ),
      FoldListResp.fromBuffer,
    );
    if (res case Success(:final response)) {
      final upMid = response.hasSubjectControl() && response.subjectControl.hasUpMid()
          ? response.subjectControl.upMid.toInt()
          : null;
      _filterSubReplies(response.replies, upMid);
    }
    return res;
  }

  static Future<LoadingState<DialogListReply>> dialogList({
    required int type,
    required int oid,
    required int root,
    required int dialog,
    required String? offset,
  }) async {
    final res = await GrpcReq.request(
      GrpcUrl.dialogList,
      DialogListReq(
        oid: Int64(oid),
        type: Int64(type),
        root: Int64(root),
        dialog: Int64(dialog),
        pagination: offset == null ? null : FeedPagination(offset: offset),
      ),
      DialogListReply.fromBuffer,
    );
    if (res case Success(:final response)) {
      final upMid = response.hasSubjectControl() && response.subjectControl.hasUpMid()
          ? response.subjectControl.upMid.toInt()
          : null;
      _filterSubReplies(response.replies, upMid);
    }
    return res;
  }

  static Future<LoadingState<SearchItemReply>> searchItem({
    required int page,
    required SearchItemType itemType,
    required int oid,
    required int type,
    String? keyword,
  }) {
    return GrpcReq.request(
      GrpcUrl.searchItem,
      SearchItemReq(
        cursor: SearchItemCursorReq(
          next: Int64(page),
          itemType: itemType,
        ),
        oid: Int64(oid),
        type: Int64(type),
        keyword: keyword,
      ),
      SearchItemReply.fromBuffer,
    );
  }

  static Future<LoadingState<TranslateReplyResp>> translateReply({
    required Int64 type,
    required Int64 oid,
    required Int64 rpid,
  }) {
    return GrpcReq.request(
      GrpcUrl.translateReply,
      TranslateReplyReq(
        type: type,
        oid: oid,
        rpids: [rpid],
      ),
      TranslateReplyResp.fromBuffer,
    );
  }
}

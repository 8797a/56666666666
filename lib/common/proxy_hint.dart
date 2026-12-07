const proxyHintType = 'Hint';

const proxyHintKeywords = [
  '请合格使用',
  '请合理使用',
  '提防网络诈骗',
  '打不开网页',
  '使用时报错更换',
  '如果都无法使用',
  '有些红了是在维护',
  '有很多地区的运营商',
  '先选全局再在GLOBAL',
];

const proxyHintTexts = [
  '请合格使用享受健康网络生活',
  '请注意提防网络诈骗，不要相信无法确认的信息',
  '打不开网页卸载浏览器插件，清理浏览器缓存',
  '使用时报错更换你本地网络，因为你网络有限制',
  '如果都无法使用，重新订阅获取新的配置(先解绑设备)',
  '先选全局再在GLOBAL中下方选一个启动',
];

bool isProxyHintName(String name) {
  return proxyHintKeywords.any(name.contains);
}

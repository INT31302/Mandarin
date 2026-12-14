# Changelog

이 프로젝트의 주요 변경사항은 [Keep a Changelog](https://keepachangelog.com/ko/1.1.0/) 형식을 따르며, 버전 관리는 [Semantic Versioning](https://semver.org/lang/ko/)을 따릅니다.

## [Unreleased]

## [1.1.0] - 2026-12-14

### Added
- 앱 버전 배지(`v1.1.0`) 및 업데이트 알림 배지 추가 (메인 창 헤더 및 설정 창)
- GitHub Releases 기반 macOS OTA 자동 업데이트 기능 추가 (앱 메뉴 `Check for Updates…`, 자동/수동 확인, SHA-256 무결성 검증, DMG 다운로드 후 자동 교체 및 재시작)

## [1.0.0] - 2026-12-14

### Added
- 이미지·동영상·오디오·PDF 포맷 변환 및 동영상에서 오디오 추출 기능
- 이미지 자르기, 메타데이터 조회, PDF 병합 및 페이지 편집 도구
- 파일 드래그 중 보조키(`Shift` 변환 / `Cmd` 도구 / `Ctrl` 동작)로 커서 위치에 호출하는 원형(Radial) 메뉴
- 출력 폴더 지정 및 이미지 변환 품질 설정
- 릴리즈 자동화 스크립트(`scripts/release.sh`) 및 GitHub Actions 릴리즈 워크플로우 추가
